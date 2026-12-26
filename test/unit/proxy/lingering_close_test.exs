defmodule Alternera.Proxy.LingeringCloseTest do
  # A refusal written at the head leaves the request body unread. These pin
  # that the lingering close lets a client still writing a large upload
  # finish it and read the refusal, and that the drain stays bounded.
  use ExUnit.Case, async: true

  alias Alternera.Proxy.LingeringClose

  @refusal "HTTP/1.1 413 Content Too Large\r\ncontent-length: 0\r\nconnection: close\r\n\r\n"
  @head "POST /upload HTTP/1.1\r\nhost: example.test\r\ncontent-length: 6291456\r\n\r\n"
  @body_size 6 * 1024 * 1024

  describe "over TCP" do
    test "a client still writing its body reads the refusal" do
      {listen, port} = listen_tcp()

      server =
        Task.async(fn ->
          {:ok, s} = :gen_tcp.accept(listen, 5_000)
          {:ok, _head} = :gen_tcp.recv(s, 0, 5_000)
          :ok = :gen_tcp.send(s, @refusal)
          LingeringClose.close(s)
        end)

      {:ok, c} = :gen_tcp.connect(~c"127.0.0.1", port, [:binary, active: false])
      :ok = :gen_tcp.send(c, @head)
      assert :ok = send_body(c, :gen_tcp)
      assert {:ok, response} = recv_all(c, :gen_tcp)
      assert response =~ "HTTP/1.1 413 "
      :ok = :gen_tcp.close(c)

      assert {:closed, drained} = Task.await(server, 10_000)
      assert drained > 0
    end

    test "stops after linger_ms under a client that never closes" do
      {listen, port} = listen_tcp()
      {:ok, c} = :gen_tcp.connect(~c"127.0.0.1", port, [:binary, active: false])
      {:ok, s} = :gen_tcp.accept(listen, 5_000)

      {elapsed_us, outcome} = :timer.tc(fn -> LingeringClose.close(s, linger_ms: 100) end)

      assert outcome == {:timeout, 0}
      assert elapsed_us < 2_000_000
      # The write side was shut down first: the client saw the FIN.
      assert {:error, :closed} = :gen_tcp.recv(c, 0, 1_000)
      :gen_tcp.close(c)
    end

    test "lets a client go after quiet_ms when it stops sending but stays open" do
      {listen, port} = listen_tcp()
      {:ok, c} = :gen_tcp.connect(~c"127.0.0.1", port, [:binary, active: false])
      {:ok, s} = :gen_tcp.accept(listen, 5_000)
      :ok = :gen_tcp.send(c, "some body bytes")

      {elapsed_us, outcome} =
        :timer.tc(fn -> LingeringClose.close(s, linger_ms: 5_000, quiet_ms: 100) end)

      assert outcome == {:quiet, 15}
      assert elapsed_us < 2_000_000
      :gen_tcp.close(c)
    end

    test "stops after max_bytes under a client that keeps sending" do
      {listen, port} = listen_tcp()
      {:ok, c} = :gen_tcp.connect(~c"127.0.0.1", port, [:binary, active: false])
      {:ok, s} = :gen_tcp.accept(listen, 5_000)

      sender = spawn(fn -> send_forever(c) end)
      on_exit(fn -> Process.exit(sender, :kill) end)

      assert {:limit, drained} = LingeringClose.close(s, linger_ms: 5_000, max_bytes: 64 * 1024)
      assert drained >= 64 * 1024
    end

    test "returns at once when the client has already closed" do
      {listen, port} = listen_tcp()
      {:ok, c} = :gen_tcp.connect(~c"127.0.0.1", port, [:binary, active: false])
      {:ok, s} = :gen_tcp.accept(listen, 5_000)
      :ok = :gen_tcp.close(c)

      {elapsed_us, {outcome, 0}} = :timer.tc(fn -> LingeringClose.close(s) end)

      assert outcome in [:closed, {:error, :econnreset}]
      assert elapsed_us < 1_000_000
    end
  end

  # Generous: a loaded CI runner has stalled a TLS handshake for more than 5 s.
  # Nothing waits this long when it works.
  @tls_wait_ms 20_000

  describe "over TLS" do
    test "a client still writing its body reads the refusal" do
      {listen, port} = listen_tls()

      server =
        Task.async(fn ->
          {:ok, t} = :ssl.transport_accept(listen, @tls_wait_ms)
          {:ok, s} = :ssl.handshake(t, @tls_wait_ms)
          {:ok, _head} = :ssl.recv(s, 0, @tls_wait_ms)
          :ok = :ssl.send(s, @refusal)
          LingeringClose.close(s)
        end)

      {:ok, c} =
        :ssl.connect(
          ~c"127.0.0.1",
          port,
          [verify: :verify_none, active: false, mode: :binary],
          @tls_wait_ms
        )

      :ok = :ssl.send(c, @head)
      assert :ok = send_body(c, :ssl)
      # No end of stream comes over TLS until the client closes: read the
      # response its framing delimits (Content-Length: 0), as Mint does.
      assert {:ok, response} = recv_head(c, :ssl)
      assert response =~ "HTTP/1.1 413 "
      :ok = :ssl.close(c)

      assert {outcome, drained} = Task.await(server, 2 * @tls_wait_ms)
      assert outcome == :closed
      assert drained > 0
    end

    test "closes at once when the client has nothing waiting" do
      {listen, port} = listen_tls()

      server =
        Task.async(fn ->
          {:ok, t} = :ssl.transport_accept(listen, @tls_wait_ms)
          {:ok, s} = :ssl.handshake(t, @tls_wait_ms)
          :timer.tc(fn -> LingeringClose.close(s) end)
        end)

      {:ok, c} =
        :ssl.connect(
          ~c"127.0.0.1",
          port,
          [verify: :verify_none, active: false, mode: :binary],
          @tls_wait_ms
        )

      assert {elapsed_us, {:idle, 0}} = Task.await(server, @tls_wait_ms)
      assert elapsed_us < 1_000_000
      :ssl.close(c)
    end
  end

  defp listen_tls do
    key = X509.PrivateKey.new_ec(:secp256r1)
    cert = X509.Certificate.self_signed(key, "/CN=lingering.test")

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

  defp recv_all(socket, mod, acc \\ "") do
    case mod.recv(socket, 0, @tls_wait_ms) do
      {:ok, data} -> recv_all(socket, mod, acc <> data)
      {:error, :closed} -> {:ok, acc}
      {:error, reason} -> {:error, reason, acc}
    end
  end

  defp recv_head(socket, mod, acc \\ "") do
    if String.ends_with?(acc, "\r\n\r\n") do
      {:ok, acc}
    else
      case mod.recv(socket, 0, @tls_wait_ms) do
        {:ok, data} -> recv_head(socket, mod, acc <> data)
        {:error, reason} -> {:error, reason, acc}
      end
    end
  end

  # The body in 64 KiB writes, as a client streaming an upload sends it: one
  # large write is queued by the driver whole and would not see a reset.
  defp send_body(socket, mod, left \\ @body_size)
  defp send_body(_socket, _mod, 0), do: :ok

  defp send_body(socket, mod, left) do
    piece = min(left, 65_536)

    case mod.send(socket, :binary.copy(<<0>>, piece)) do
      :ok -> send_body(socket, mod, left - piece)
      error -> error
    end
  end

  defp send_forever(socket) do
    case :gen_tcp.send(socket, :binary.copy(<<0>>, 16 * 1024)) do
      :ok -> send_forever(socket)
      {:error, _} -> :ok
    end
  end
end
