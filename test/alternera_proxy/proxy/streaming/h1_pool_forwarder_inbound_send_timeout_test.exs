defmodule AlterneraProxy.Proxy.Streaming.H1PoolForwarderInboundSendTimeoutTest do
  @moduledoc """
  A client that stops READING must not pin an upstream pool worker.

  `@drain_budget_ms` already bounds the mirror image — a client that stops
  SENDING — precisely because it "would otherwise pin both resources" and
  "exhaust the H1 pool". The response side had no such bound: neither listener
  sets a `send_timeout` and an accepted socket inherits the listener's options,
  so the write blocked for ever. `do_proxy_exchange/3` runs INSIDE the
  NimblePool checkout function, so that writer holds a worker the whole time,
  and 16 such clients (the default pool size) exhaust a pool key. The handler
  does not trap exits, so the stale sweep did eventually kill it — after 300 s.

  Asserted on the socket OPTIONS rather than by filling buffers: how many bytes
  a loopback socket absorbs before a write blocks is platform-dependent (a CI
  run on Linux swallowed 2.39 MiB where macOS took a few hundred KiB), and a
  byte-count assertion written that way fails on the other machine.
  """

  # async: false — the send-timeout test rewrites :alternera_proxy, :inbound.
  use ExUnit.Case, async: false

  alias AlterneraProxy.Proxy.Streaming.H1PoolForwarder

  setup do
    AlterneraProxy.TestHelpers.checkout_proxy_repos!()

    inbound = Application.get_env(:alternera_proxy, :inbound, [])
    on_exit(fn -> Application.put_env(:alternera_proxy, :inbound, inbound) end)

    :ok
  end

  test "the inbound socket is given a bounded, self-closing send" do
    {client, server} = start_forwarder()

    assert {:ok, [send_timeout: 30_000, send_timeout_close: true]} =
             await_opts(server)

    :gen_tcp.close(client)
  end

  test "the bound is configurable through inbound_send_timeout_ms" do
    # The knob an operator reaches for; `ALTERNERA_PROXY_INBOUND_SEND_TIMEOUT_MS`
    # lands in exactly this place via runtime.exs.
    Application.put_env(
      :alternera_proxy,
      :inbound,
      Keyword.put(Application.get_env(:alternera_proxy, :inbound, []), :send_timeout_ms, 250)
    )

    {client, server} = start_forwarder()

    assert {:ok, [send_timeout: 250, send_timeout_close: true]} = await_opts(server)

    :gen_tcp.close(client)
  end

  test "send_timeout_close is what makes the timeout safe" do
    # Without it the socket stays open after a timeout with an unknown number
    # of bytes written — unusable, but nothing would say so. This is the one
    # option that must never be dropped while keeping the other, so it gets
    # its own assertion rather than riding along in the tuple above.
    {client, server} = start_forwarder()

    assert {:ok, opts} = await_opts(server)
    assert Keyword.fetch!(opts, :send_timeout_close) == true

    :gen_tcp.close(client)
  end

  # The forwarder sets these before it reads anything, so there is no request
  # to drive — but "before it reads anything" is still asynchronous to us.
  #
  # Always reads BOTH options, whatever the caller asserts on: `send_timeout`
  # is the one that reads `:infinity` until the forwarder has run, so it is the
  # only usable "has it happened yet" signal. Polling on `send_timeout_close`
  # alone returned `false` on the first read and raced every time.
  defp await_opts(socket) do
    Enum.reduce_while(1..200, nil, fn _, _ ->
      case :inet.getopts(socket, [:send_timeout, :send_timeout_close]) do
        {:ok, opts} = result ->
          # `send_timeout` reads as `:infinity` until the forwarder sets it.
          if Keyword.get(opts, :send_timeout, 0) == :infinity do
            Process.sleep(10)
            {:cont, nil}
          else
            {:halt, result}
          end

        other ->
          {:halt, other}
      end
    end)
  end

  defp start_forwarder do
    {:ok, listener} = :gen_tcp.listen(0, [:binary, active: false, reuseaddr: true])
    {:ok, port} = :inet.port(listener)

    {:ok, client} = :gen_tcp.connect({127, 0, 0, 1}, port, [:binary, active: false])
    {:ok, server} = :gen_tcp.accept(listener, 5_000)
    :gen_tcp.close(listener)

    test_pid = self()

    forwarder =
      spawn(fn ->
        result =
          H1PoolForwarder.handle_connection(server,
            tenant_id: "h1pf-send-timeout",
            upstream_scheme: :http
          )

        send(test_pid, {:forwarder_done, result})
      end)

    # Accepted in THIS process so the socket reference is ours to inspect;
    # ownership then moves to the forwarder, which is what actually reads it.
    :ok = :gen_tcp.controlling_process(server, forwarder)

    on_exit(fn ->
      :gen_tcp.close(client)
      :gen_tcp.close(server)
    end)

    {client, server}
  end
end
