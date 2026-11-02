defmodule AlterneraProxy.Proxy.TlsBodyDrainTest do
  @moduledoc """
  Over a real TLS loopback: after a drain the next bytes on the socket are
  the request pipelined behind the body, parsed as one.
  """

  use ExUnit.Case, async: true

  alias AlterneraProxy.Proxy.TlsBodyDrain

  @timeout 5_000
  @next_request "GET /next HTTP/1.1\r\nHost: a\r\n\r\n"

  setup do
    key = [key: {:rsa, 2048, 65_537}, digest: :sha256]

    %{server_config: server, client_config: client} =
      :public_key.pkix_test_data(%{
        server_chain: %{root: key, intermediates: [], peer: key},
        client_chain: %{root: key, intermediates: [], peer: key}
      })

    {:ok, listener} =
      :ssl.listen(0, server ++ [:binary, active: false, reuseaddr: true, versions: [:"tlsv1.3"]])

    {:ok, {_ip, port}} = :ssl.sockname(listener)

    # The accepted socket belongs to this process; so must the client's.
    parent = self()

    acceptor =
      Task.async(fn ->
        {:ok, accepted} = :ssl.transport_accept(listener, @timeout)
        {:ok, server_socket} = :ssl.handshake(accepted, @timeout)
        :ok = :ssl.controlling_process(server_socket, parent)
        server_socket
      end)

    {:ok, client_socket} =
      :ssl.connect(
        ~c"127.0.0.1",
        port,
        client ++ [:binary, active: false, verify: :verify_none, versions: [:"tlsv1.3"]],
        @timeout
      )

    server_socket = Task.await(acceptor, @timeout)

    on_exit(fn -> :ssl.close(listener) end)

    %{server: server_socket, client: client_socket}
  end

  defp next_request(socket) do
    :ok = :ssl.setopts(socket, [{:packet, :http_bin}])
    :ssl.recv(socket, 0, @timeout)
  end

  defp send_async(client, bytes) do
    Task.async(fn -> :ssl.send(client, bytes) end)
  end

  test "an undrained body is what the next read sees", %{server: server, client: client} do
    :ok = :ssl.send(client, "not a request line\r\n" <> @next_request)

    assert {:ok, {:http_error, _}} = next_request(server)
  end

  test "drains a body larger than one piece", %{server: server, client: client} do
    body = :binary.copy("x", 300_000)
    sender = send_async(client, body <> @next_request)

    assert :ok = TlsBodyDrain.drain_length(server, byte_size(body), @timeout)
    assert :ok = Task.await(sender, @timeout)
    assert {:ok, {:http_request, :GET, {:abs_path, "/next"}, _}} = next_request(server)
  end

  test "drains a chunked body with extensions and trailers", %{server: server, client: client} do
    big = :binary.copy("y", 70_000)
    size = Integer.to_string(byte_size(big), 16)

    wire =
      "5;name=value\r\nhello\r\n#{size}\r\n#{big}\r\n0\r\nX-Trailer: 1\r\n\r\n" <> @next_request

    sender = send_async(client, wire)
    {:ok, before} = :ssl.getopts(server, [:packet_size])

    assert :ok = TlsBodyDrain.drain_chunked(server, @timeout)
    assert :ok = Task.await(sender, @timeout)
    assert {:ok, ^before} = :ssl.getopts(server, [:packet_size])
    assert {:ok, {:http_request, :GET, {:abs_path, "/next"}, _}} = next_request(server)
  end

  test "refuses a chunk size that is not hex", %{server: server, client: client} do
    :ok = :ssl.send(client, "-1\r\n")

    assert {:error, :invalid_chunk_size} = TlsBodyDrain.drain_chunked(server, @timeout)
  end

  test "refuses a chunk that does not end where its size says", %{
    server: server,
    client: client
  } do
    :ok = :ssl.send(client, "3\r\nhello\r\n")

    assert {:error, :invalid_chunk_end} = TlsBodyDrain.drain_chunked(server, @timeout)
  end

  test "refuses a chunk line with no end", %{server: server, client: client} do
    sender = send_async(client, :binary.copy("a", 20_000))

    assert {:error, _reason} = TlsBodyDrain.drain_chunked(server, 500)
    Task.shutdown(sender, :brutal_kill)
  end

  test "a trickle cannot outlast the deadline", %{server: server, client: client} do
    dripper =
      Task.async(fn ->
        Enum.each(1..200, fn _ ->
          :ssl.send(client, :binary.copy("x", 70_000))
          Process.sleep(10)
        end)
      end)

    assert {:error, :drain_deadline} =
             TlsBodyDrain.drain_length(server, 100_000_000, @timeout, 100)

    Task.shutdown(dripper, :brutal_kill)
  end

  test "reports a connection that closes mid-body", %{server: server, client: client} do
    :ok = :ssl.send(client, "short")
    :ok = :ssl.close(client)

    assert {:error, :closed} = TlsBodyDrain.drain_length(server, 1_000, @timeout)
  end
end
