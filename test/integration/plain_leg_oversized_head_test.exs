defmodule AlterneraProxy.Integration.PlainLegOversizedHeadTest do
  @moduledoc """
  A request head that outgrows the head cap on the forward door, before it
  is complete: `431` when the header fields are what grew, `400` when the
  request line itself never ended.

  The forward door reads a head to its end before it authenticates, so a
  credential in a later segment is seen before the source address is used
  (FWD-2 of `docs/PROXY_SECURITY_REVIEW.md`). That put the oversized heads
  of address-authenticated clients in this read loop, which answered `431`
  for both, where the forwarder they used to reach makes the split:
  `http11probe-forward`'s `MAL-LONG-METHOD` (a 100 KB method name) went
  from `400` to `431`.
  """

  # async: false — starts the forward listener under its registered name.

  use AlterneraProxy.DataCase, async: false

  import AlterneraProxy.SecureIngressTestHelpers

  @moduletag :integration
  @moduletag timeout: 60_000

  setup do
    %{port: port} = start_forward_proxy!()
    {:ok, sock} = :gen_tcp.connect(~c"127.0.0.1", port, [:binary, active: false], 5_000)
    on_exit(fn -> :gen_tcp.close(sock) end)

    %{sock: sock}
  end

  # The door answers and closes as soon as the cap is passed, which can be
  # while the rest is still being written: a failed send is not the subject.
  defp send_all(sock, bytes) do
    _ = :gen_tcp.send(sock, bytes)
    :ok
  end

  defp status_line(sock, acc \\ <<>>) do
    case :gen_tcp.recv(sock, 0, 5_000) do
      {:ok, bytes} ->
        acc = acc <> bytes

        case :binary.split(acc, "\r\n") do
          [line, _rest] -> line
          [_incomplete] -> status_line(sock, acc)
        end

      {:error, reason} ->
        flunk("no status line, the connection ended with #{inspect(reason)}: #{inspect(acc)}")
    end
  end

  test "a request line that never ends inside the cap is answered 400", ctx do
    send_all(ctx.sock, String.duplicate("A", 100_000))

    assert status_line(ctx.sock) =~ ~r{^HTTP/1\.1 400 }
  end

  test "header fields that outgrow the cap are answered 431", ctx do
    fields = for n <- 1..20, do: "X-Filler-#{n}: #{String.duplicate("a", 4_000)}\r\n"
    send_all(ctx.sock, ["GET http://example.com/ HTTP/1.1\r\n" | fields])

    assert status_line(ctx.sock) =~ ~r{^HTTP/1\.1 431 }
  end
end
