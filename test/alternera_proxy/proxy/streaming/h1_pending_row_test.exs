defmodule AlterneraProxy.Proxy.Streaming.H1PendingRowTest do
  @moduledoc """
  Codec-level companion to `RecordingPendingBroadcastTest`: it is
  `H1PoolForwarder` that has to call `Recording.emit_pending/2`, and it has to
  call it early enough to matter. This drives a real request through the
  forwarder against an upstream that refuses to answer until told to, and
  asserts the monitor already has the row while the exchange is still open.

  That "while it is still open" ordering is the entire feature. A test that
  only checked the broadcast eventually arrives would still pass with the
  call sitting next to `Recording.emit/2`, which is exactly the bug.
  """
  use ExUnit.Case, async: true

  alias AlterneraProxy.Proxy.Streaming.H1PoolForwarder
  alias AlterneraProxy.StreamBuffer
  alias AlterneraProxy.StreamTypes

  setup do
    AlterneraProxy.TestHelpers.checkout_proxy_repos!(shared: false)

    # The application's StreamBuffer, deliberately NOT a test instance:
    # `start_test_instance/2` is resolved through the caller's process
    # dictionary, and the broadcast under test is made from the forwarder's own
    # process, which would never see it.
    tenant = AlterneraProxy.TestHelpers.create_tenant(%{})
    stream = StreamTypes.http_exchanges(StreamTypes.normalize_tenant_id(tenant.id))
    StreamBuffer.subscribe([stream], self())
    on_exit(fn -> StreamBuffer.unsubscribe(self()) end)

    %{tenant: tenant, stream: stream}
  end

  # An upstream that reads the request head and then blocks until the test
  # sends `:respond` — standing in for a slow origin, which is precisely when
  # an operator wants the in-flight row.
  defp start_held_upstream do
    {:ok, listener} = :gen_tcp.listen(0, [:binary, active: false, reuseaddr: true])
    {:ok, port} = :inet.port(listener)
    parent = self()

    pid =
      spawn_link(fn ->
        {:ok, sock} = :gen_tcp.accept(listener, 5_000)
        :gen_tcp.close(listener)
        {:ok, _head} = read_head(sock)
        send(parent, :upstream_has_request)

        receive do
          :respond ->
            :gen_tcp.send(
              sock,
              "HTTP/1.1 200 OK\r\nContent-Length: 2\r\nConnection: close\r\n\r\nok"
            )

            :gen_tcp.close(sock)
        after
          5_000 -> :gen_tcp.close(sock)
        end
      end)

    {port, pid}
  end

  defp read_head(sock, acc \\ <<>>) do
    if String.contains?(acc, "\r\n\r\n") do
      {:ok, acc}
    else
      case :gen_tcp.recv(sock, 0, 5_000) do
        {:ok, bytes} -> read_head(sock, acc <> bytes)
        err -> err
      end
    end
  end

  defp start_forwarder(opts) do
    {:ok, listener} = :gen_tcp.listen(0, [:binary, active: false, reuseaddr: true])
    {:ok, port} = :inet.port(listener)

    parent = self()
    ref = make_ref()

    spawn_link(fn ->
      {:ok, sock} = :gen_tcp.accept(listener, 5_000)
      :gen_tcp.close(listener)
      :ok = :gen_tcp.controlling_process(sock, parent)
      send(parent, {ref, sock})
    end)

    {:ok, client_sock} = :gen_tcp.connect({127, 0, 0, 1}, port, [:binary, active: false])

    inbound_sock =
      receive do
        {^ref, s} -> s
      after
        2_000 -> raise "inbound accept timeout"
      end

    {client_sock, Task.async(fn -> H1PoolForwarder.handle_connection(inbound_sock, opts) end)}
  end

  defp await_pending(stream) do
    assert_receive {:stream_batch, ^stream, batch}, 3_000

    case Enum.find_value(batch.messages, fn
           {:new_request, req} -> req
           _ -> nil
         end) do
      nil -> await_pending(stream)
      req -> req
    end
  end

  test "the row reaches the monitor while the request is still in flight", %{
    tenant: tenant,
    stream: stream
  } do
    {upstream_port, upstream} = start_held_upstream()

    {client_sock, task} =
      start_forwarder(tenant_id: tenant.id, upstream_scheme: :http, client_ip: "10.1.2.3")

    :ok =
      :gen_tcp.send(
        client_sock,
        "GET /slow?q=1 HTTP/1.1\r\n" <>
          "Host: 127.0.0.1:#{upstream_port}\r\n" <>
          "Connection: close\r\n\r\n"
      )

    assert_receive :upstream_has_request, 3_000

    # The upstream is still holding the response — nothing has been written
    # back to the client, and no exchange row exists yet.
    pending = await_pending(stream)

    assert pending.method == "GET"
    # Query string included, because that is what the streaming path persists
    # as the exchange's `url` — the pending row has to match it or a URL filter
    # would flip its verdict when the completed row replaces the pending one.
    assert pending.url == "http://127.0.0.1:#{upstream_port}/slow?q=1"
    assert pending.query_params == %{"q" => "1"}
    assert pending.client_ip == "10.1.2.3"
    assert pending.client_protocol == "HTTP/1.1"
    assert pending.direction == :forward

    send(upstream, :respond)

    assert {:ok, response} = :gen_tcp.recv(client_sock, 0, 3_000)
    assert response =~ "HTTP/1.1 200"

    :gen_tcp.close(client_sock)
    Task.shutdown(task, :brutal_kill)
  end
end
