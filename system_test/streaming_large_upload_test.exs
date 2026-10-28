Code.require_file("system_test/support/system_test_bootstrap.ex")
Code.require_file("system_test/support/streaming_raw_upstream_helper.ex")
AlterneraProxy.SystemTest.Bootstrap.start()

ExUnit.start(autorun: false)

defmodule AlterneraProxy.SystemTest.StreamingLargeUploadTest do
  @moduledoc """
  Acceptance Scenario 8 (spec § 021-implement-a-byte): a client uploads a
  large request body. The proxy streams bytes upstream as they arrive
  instead of buffering the entire body in memory; capture is bounded by
  `@capture_max_bytes` (FR-009).

  We test with a smaller (50 MB) body in CI rather than multi-GB; the
  streaming property is the same — peak memory is bounded by the chunk
  size and the capture cap, not the total body size.
  """
  use ExUnit.Case, async: false
  @moduletag :system_test
  @moduletag :streaming
  @moduletag timeout: 60_000

  alias AlterneraProxy.SystemTest.StreamingRawUpstreamHelper, as: BF
  alias AlterneraProxy.SystemTest.SystemTestHelper

  setup_all do
    {proxy_running, _phoenix_running} = SystemTestHelper.verify_services_running()
    unless proxy_running, do: raise("Proxy server must be running on port 8888")
    :ok
  end

  test "large body streams through without memory ballooning" do
    body_size = 8 * 1024 * 1024

    {:ok, listen} =
      :gen_tcp.listen(0, [:binary, active: false, reuseaddr: true, ip: {127, 0, 0, 1}])

    {:ok, upstream_port} = :inet.port(listen)

    parent = self()
    ref = make_ref()

    server_task =
      Task.async(fn ->
        send(parent, {ref, :listening})
        {:ok, sock} = :gen_tcp.accept(listen, 10_000)

        # Drain the entire request — count bytes received, do not accumulate.
        {received, head} = drain_count_request(sock, 0, 30_000, body_size)

        response = "HTTP/1.1 200 OK\r\nContent-Length: 2\r\nConnection: close\r\n\r\nOK"
        :gen_tcp.send(sock, response)
        Process.sleep(50)
        :gen_tcp.close(sock)
        :gen_tcp.close(listen)
        {received, head}
      end)

    receive do
      {^ref, :listening} -> :ok
    after
      1_000 -> :ok
    end

    # Memory baseline before streaming the body.
    mem_before = :erlang.memory(:total)

    {:ok, sock} = BF.connect_proxy(timeout: 10_000)

    head =
      [
        "POST /stream HTTP/1.1\r\n",
        "Host: 127.0.0.1:#{upstream_port}\r\n",
        "User-Agent: BFStreaming/1.0\r\n",
        "Content-Type: application/octet-stream\r\n",
        "Content-Length: #{body_size}\r\n",
        "\r\n"
      ]
      |> IO.iodata_to_binary()

    :ok = :gen_tcp.send(sock, head)

    chunk = :crypto.strong_rand_bytes(64 * 1024)
    chunks = div(body_size, byte_size(chunk))

    Enum.each(1..chunks, fn _ ->
      :ok = :gen_tcp.send(sock, chunk)
    end)

    # Read response and close.
    _ = BF.recv_response(sock, 10_000)
    :gen_tcp.close(sock)

    {received, head} = Task.await(server_task, 30_000)

    # Total received = head + body. Subtract head size to compare body size.
    head_bytes = byte_size(head) + 4
    body_received = received - head_bytes

    assert body_received == body_size,
           "Upstream received #{body_received} body bytes of #{body_size} expected " <>
             "(total #{received}, head #{head_bytes})"

    mem_after = :erlang.memory(:total)
    growth = mem_after - mem_before

    # Allow generous slack (BEAM tends to grow heap during the test).
    # The point is that growth is not proportional to body size; if we
    # buffered the whole body we'd see >= body_size growth. Cap at half
    # the body size to detect regressions.
    assert growth < div(body_size, 2),
           "Memory growth #{growth} bytes during #{body_size}-byte upload " <>
             "suggests body was buffered, not streamed"
  end

  defp drain_count_request(sock, count, timeout, body_size) do
    drain_count_request(sock, count, timeout, body_size, <<>>, false)
  end

  defp drain_count_request(sock, count, timeout, body_size, head_acc, headers_done) do
    case :gen_tcp.recv(sock, 0, timeout) do
      {:ok, data} ->
        new_count = count + byte_size(data)

        {head_acc, headers_done} =
          if headers_done do
            {head_acc, true}
          else
            new_acc = head_acc <> data

            if String.contains?(new_acc, "\r\n\r\n") do
              [h, _b] = :binary.split(new_acc, "\r\n\r\n")
              {h, true}
            else
              {new_acc, false}
            end
          end

        # Stop once the FULL body has arrived (head + body_size body bytes).
        # The head size is only known after the CRLFCRLF terminator, so we
        # keep draining until then. A previous "body_size + 100" guess for the
        # head was wrong — the proxy's forwarded head is ~142 bytes, so the
        # loop could return one read early (before the body's tail arrived),
        # depending on TCP segmentation, yielding an intermittent short count.
        body_received = if headers_done, do: new_count - (byte_size(head_acc) + 4), else: 0

        if headers_done and body_received >= body_size do
          {new_count, head_acc}
        else
          drain_count_request(sock, new_count, timeout, body_size, head_acc, headers_done)
        end

      {:error, :closed} ->
        {count, head_acc}

      {:error, _} ->
        {count, head_acc}
    end
  end
end

ExUnit.run()
