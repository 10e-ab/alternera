defmodule AlterneraProxy.Integration.PlainLegHeadDeadlineTest do
  @moduledoc """
  The first request head of a plain connection to the forward door has one
  deadline, `initial_request_timeout_ms` from its first bytes (finding FWD-5
  of `docs/PROXY_SECURITY_REVIEW.md`).

  Every read used to get a fresh timeout, so a client that sent a little
  within each one held its connection, unauthenticated, for as long as it
  cared to: bounded by the head's size alone on the streaming path, and by
  the header count on the `CONNECT` path.
  """

  # async: false — rewrites :alternera_proxy, :inbound and starts the forward
  # listener under its registered name.

  use AlterneraProxy.DataCase, async: false

  import AlterneraProxy.SecureIngressTestHelpers

  @moduletag :integration
  @moduletag timeout: 60_000

  @deadline_ms 600
  @gap_ms 200

  setup do
    original = Application.get_env(:alternera_proxy, :inbound, [])

    Application.put_env(
      :alternera_proxy,
      :inbound,
      Keyword.put(original, :initial_request_timeout_ms, @deadline_ms)
    )

    on_exit(fn -> Application.put_env(:alternera_proxy, :inbound, original) end)

    %{port: port} = start_forward_proxy!()
    {:ok, sock} = :gen_tcp.connect(~c"127.0.0.1", port, [:binary, active: false], 5_000)
    on_exit(fn -> :gen_tcp.close(sock) end)

    %{sock: sock}
  end

  # One header line every `@gap_ms`, each well inside the timeout, for twice
  # the deadline. The blank line that would end the head never comes.
  defp trickle_headers(sock) do
    for n <- 1..div(2 * @deadline_ms, @gap_ms) do
      Process.sleep(@gap_ms)
      # The door may have closed already; that is what the test is about.
      _ = :gen_tcp.send(sock, "X-Slow-#{n}: 1\r\n")
    end

    :ok
  end

  # Whether the door has closed the connection, reading past anything it
  # answered first.
  defp closed?(sock) do
    case :gen_tcp.recv(sock, 0, 100) do
      {:ok, _answer} -> closed?(sock)
      {:error, :closed} -> true
      {:error, :timeout} -> false
    end
  end

  test "a head sent in pieces inside the deadline is served", ctx do
    :ok = :gen_tcp.send(ctx.sock, "GET http://example.com/ HTTP/1.1\r\n")
    Process.sleep(100)
    :ok = :gen_tcp.send(ctx.sock, "Host: example.com\r\n\r\n")

    assert {:ok, response} = :gen_tcp.recv(ctx.sock, 0, 5_000)
    assert response =~ "HTTP/1.1 407"
  end

  test "a request head trickled past the deadline ends the connection", ctx do
    :ok = :gen_tcp.send(ctx.sock, "GET http://example.com/ HTTP/1.1\r\n")
    :ok = trickle_headers(ctx.sock)

    assert closed?(ctx.sock)
  end

  test "a CONNECT head trickled past the deadline ends the connection", ctx do
    :ok = :gen_tcp.send(ctx.sock, "CONNECT example.com:443 HTTP/1.1\r\n")
    :ok = trickle_headers(ctx.sock)

    assert closed?(ctx.sock)
  end
end
