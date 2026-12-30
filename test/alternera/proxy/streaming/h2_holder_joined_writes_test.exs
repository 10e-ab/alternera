defmodule Alternera.Proxy.Streaming.H2HolderJoinedWritesTest do
  @moduledoc """
  The holder joins what it has to write while messages wait for it: one
  socket write for many frames (`H2ConnectionHolder.queue_frame/2`). Each
  test suspends the holder, so that what it is sent is all in its mailbox
  when it goes on, and counts the writes on its socket.
  """
  use ExUnit.Case, async: true

  import ExUnit.CaptureLog

  alias Alternera.Proxy.Streaming.{H2ConnectionHolder, H2FrameRouter, H2HpackCodecPair}

  defp holder_and_peer(opts \\ []) do
    {:ok, listener} = :gen_tcp.listen(0, [:binary, active: false, reuseaddr: true])
    {:ok, port} = :inet.port(listener)
    {:ok, peer} = :gen_tcp.connect({127, 0, 0, 1}, port, [:binary, active: false])
    {:ok, socket} = :gen_tcp.accept(listener, 1_000)
    :gen_tcp.close(listener)

    {:ok, holder} =
      H2ConnectionHolder.start_link(
        [
          upstream_socket: socket,
          tenant_id: "test-tenant",
          host: "upstream.example",
          port: 443,
          scheme: :https,
          defer_activate: true,
          idle_close_ms: 60_000,
          peer_settings: %{max_concurrent_streams: 1_000}
        ] ++ opts
      )

    :ok = :gen_tcp.controlling_process(socket, holder)
    :ok = H2ConnectionHolder.activate(holder)
    {holder, peer, socket}
  end

  defp request(path) do
    [
      {":method", "GET"},
      {":scheme", "https"},
      {":authority", "upstream.example"},
      {":path", path}
    ]
  end

  # One caller per request, each in the holder's mailbox before the next is
  # sent, so their order is known.
  defp queue_requests(holder, range) do
    for n <- range do
      waiting = queue_len(holder)
      parent = self()

      pid =
        spawn_link(fn ->
          send(
            parent,
            {:opened, n, H2ConnectionHolder.open_stream(holder, request("/#{n}"), true)}
          )

          Process.sleep(:infinity)
        end)

      wait_until(fn -> queue_len(holder) > waiting end)
      pid
    end
  end

  defp queue_len(pid), do: pid |> Process.info(:message_queue_len) |> elem(1)

  defp wait_until(fun, tries \\ 500) do
    cond do
      fun.() -> :ok
      tries == 0 -> flunk("condition not met in time")
      true -> Process.sleep(2) && wait_until(fun, tries - 1)
    end
  end

  defp writes(socket) do
    {:ok, [send_cnt: count]} = :inet.getstat(socket, [:send_cnt])
    count
  end

  defp frames(peer, count, acc \\ [], router \\ H2FrameRouter.new())
  defp frames(_peer, count, acc, _router) when length(acc) >= count, do: acc

  defp frames(peer, count, acc, router) do
    {:ok, bytes} = :gen_tcp.recv(peer, 0, 1_000)
    {:ok, frames, router} = H2FrameRouter.feed(router, bytes)
    frames(peer, count, acc ++ frames, router)
  end

  defp paths(frames) do
    {paths, _codec} =
      Enum.map_reduce(frames, H2HpackCodecPair.new(4096, 4096), fn
        {:headers, sid, true, _end_headers?, block}, codec ->
          {:ok, headers, codec} = H2HpackCodecPair.decode(codec, block)
          {{sid, headers |> List.keyfind(":path", 0) |> elem(1)}, codec}
      end)

    paths
  end

  test "requests that wait together go out in one write, in order" do
    {holder, peer, socket} = holder_and_peer()
    before = writes(socket)

    :sys.suspend(holder)
    queue_requests(holder, 1..20)
    :sys.resume(holder)

    assert paths(frames(peer, 20)) == for(n <- 1..20, do: {2 * n - 1, "/#{n}"})
    assert writes(socket) - before == 1
  end

  test "a request on its own is written at once" do
    {holder, peer, socket} = holder_and_peer()
    before = writes(socket)

    for n <- 1..3 do
      assert {:ok, _handle} = H2ConnectionHolder.open_stream(holder, request("/#{n}"), true)
      assert [{:headers, _sid, true, _end_headers?, _block}] = frames(peer, 1)
    end

    assert writes(socket) - before == 3
  end

  test "a long queue is written every 64 frames, not at its end" do
    {holder, peer, socket} = holder_and_peer()
    before = writes(socket)

    :sys.suspend(holder)
    queue_requests(holder, 1..130)
    :sys.resume(holder)

    assert length(frames(peer, 130)) == 130
    assert writes(socket) - before == 3
  end

  test "a request waits for no more than 64 messages that queue nothing" do
    Process.flag(:trap_exit, true)
    {holder, peer, _socket} = holder_and_peer()

    # The crash at the end writes nothing, so what the peer gets was written
    # while messages still waited.
    capture_log(fn ->
      :sys.suspend(holder)
      queue_requests(holder, 1..1)
      for _ <- 1..64, do: send(holder, :queues_nothing)
      GenServer.cast(holder, {:ack_recv_many, :not_a_list})
      :sys.resume(holder)
      assert_receive {:EXIT, ^holder, {_error, _stacktrace}}, 1_000
    end)

    assert paths(frames(peer, 1)) == [{1, "/1"}]
  end

  test "large header blocks are written before they pass 64 KiB together" do
    {holder, peer, socket} = holder_and_peer()
    before = writes(socket)
    parent = self()
    # Letters HPACK's Huffman code does not shorten below 5 bits.
    cookie = Base.encode16(:crypto.strong_rand_bytes(15_000))

    :sys.suspend(holder)

    for n <- 1..6 do
      waiting = queue_len(holder)

      spawn_link(fn ->
        headers = request("/#{n}") ++ [{"cookie", "#{n}" <> cookie}]
        send(parent, {:opened, n, H2ConnectionHolder.open_stream(holder, headers, true)})
        Process.sleep(:infinity)
      end)

      wait_until(fn -> queue_len(holder) > waiting end)
    end

    :sys.resume(holder)

    assert length(frames(peer, 6)) == 6
    assert writes(socket) - before > 1
  end

  test "a system message behind a request does not strand it" do
    {holder, peer, _socket} = holder_and_peer()

    :sys.suspend(holder)
    queue_requests(holder, 1..1)
    waiting = queue_len(holder)
    spawn_link(fn -> :sys.get_status(holder) end)
    # A suspended process answers system messages at once: resume and the
    # status call are read after the request that is already waiting.
    wait_until(fn -> queue_len(holder) >= waiting end)
    :sys.resume(holder)
    :sys.get_state(holder)

    assert paths(frames(peer, 1)) == [{1, "/1"}]
  end

  test "an orderly stop writes what is queued before it closes" do
    {holder, peer, _socket} = holder_and_peer()

    :sys.suspend(holder)
    queue_requests(holder, 1..3)
    GenServer.cast(holder, :close_when_idle)
    :sys.resume(holder)
    :ok = GenServer.stop(holder)

    assert length(frames(peer, 3)) == 3
    assert {:error, :closed} = :gen_tcp.recv(peer, 0, 1_000)
  end

  test "a crash does not write the queue: it may have been written already" do
    Process.flag(:trap_exit, true)
    {holder, peer, _socket} = holder_and_peer()

    # Only to keep the crash report out of the test output.
    capture_log(fn ->
      :sys.suspend(holder)
      queue_requests(holder, 1..1)
      GenServer.cast(holder, {:ack_recv_many, :not_a_list})
      :sys.resume(holder)
      assert_receive {:EXIT, ^holder, {_error, _stacktrace}}, 1_000
    end)

    assert {:error, :closed} = :gen_tcp.recv(peer, 0, 1_000)
  end

  test "nothing is written to a socket the upstream has closed" do
    Process.flag(:trap_exit, true)
    Alternera.LogLevelHelpers.raise_module_level(H2ConnectionHolder, :warning)
    {holder, peer, _socket} = holder_and_peer()

    log =
      capture_log(fn ->
        :sys.suspend(holder)
        queue_requests(holder, 1..1)
        waiting = queue_len(holder)
        :gen_tcp.close(peer)
        wait_until(fn -> queue_len(holder) > waiting end)
        :sys.resume(holder)
        assert_receive {:EXIT, ^holder, :normal}, 1_000
      end)

    refute log =~ "upstream send failed"
  end

  test "request DATA is reported once, when it is written" do
    {holder, peer, socket} = holder_and_peer()

    {:ok, %{ref: ref} = handle} =
      H2ConnectionHolder.open_stream(holder, request("/up"), false, ack_sends: true)

    assert [{:headers, 1, false, _end_headers?, _block}] = frames(peer, 1)
    before = writes(socket)

    :sys.suspend(holder)
    for _ <- 1..5, do: :ok = H2ConnectionHolder.send_data_async(handle, "0123456789", false)
    :ok = H2ConnectionHolder.send_data_async(handle, "end", true)
    :sys.resume(holder)

    assert_receive {:h2_stream, ^ref, {:data_sent, 53}}, 1_000
    refute_received {:h2_stream, ^ref, {:data_sent, _}}
    assert writes(socket) - before == 1

    data = for {:data, 1, _end?, bytes, _size} <- frames(peer, 6), into: "", do: bytes
    assert data == String.duplicate("0123456789", 5) <> "end"
  end
end
