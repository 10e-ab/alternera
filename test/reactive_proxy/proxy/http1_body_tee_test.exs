defmodule ReactiveProxy.Proxy.Http1BodyTeeTest do
  use ExUnit.Case, async: true

  alias ReactiveProxy.Proxy.Streaming.Http1BodyTee

  # Mock socket that implements just enough of the gen_tcp interface used by the tee.
  # Uses a GenServer to record sent bytes and serve received bytes from a queue.
  defmodule MockSocket do
    use GenServer

    def start_link(opts \\ []) do
      GenServer.start_link(__MODULE__, opts)
    end

    def push_recv(pid, bytes), do: GenServer.call(pid, {:push_recv, bytes})
    def close_recv(pid), do: GenServer.call(pid, :close_recv)
    def sent(pid), do: GenServer.call(pid, :sent)
    def set_send_delay(pid, ms), do: GenServer.call(pid, {:send_delay, ms})

    @impl true
    def init(opts) do
      {:ok,
       %{
         recv_buf: <<>>,
         recv_waiters: :queue.new(),
         sent: <<>>,
         send_delay: Keyword.get(opts, :send_delay, 0),
         closed: false
       }}
    end

    @impl true
    def handle_call({:push_recv, bytes}, _from, state) do
      state = %{state | recv_buf: state.recv_buf <> bytes}
      {:reply, :ok, drain_waiters(state)}
    end

    def handle_call(:close_recv, _from, state) do
      {:reply, :ok, drain_waiters(%{state | closed: true})}
    end

    def handle_call({:recv, len, _timeout}, from, state) do
      state = %{state | recv_waiters: :queue.in({from, len}, state.recv_waiters)}
      {:noreply, drain_waiters(state)}
    end

    def handle_call({:send, data}, _from, state) do
      if state.send_delay > 0, do: Process.sleep(state.send_delay)
      {:reply, :ok, %{state | sent: state.sent <> IO.iodata_to_binary(data)}}
    end

    def handle_call(:sent, _from, state), do: {:reply, state.sent, state}
    def handle_call({:send_delay, ms}, _from, state), do: {:reply, :ok, %{state | send_delay: ms}}

    defp drain_waiters(state) do
      case :queue.out(state.recv_waiters) do
        {{:value, {from, len}}, waiters} ->
          want = if len == 0, do: byte_size(state.recv_buf), else: len

          cond do
            want > 0 and byte_size(state.recv_buf) >= want ->
              <<chunk::binary-size(want), rest::binary>> = state.recv_buf
              GenServer.reply(from, {:ok, chunk})
              drain_waiters(%{state | recv_waiters: waiters, recv_buf: rest})

            state.closed ->
              GenServer.reply(from, {:error, :closed})
              drain_waiters(%{state | recv_waiters: waiters})

            true ->
              state
          end

        {:empty, _} ->
          state
      end
    end
  end

  defp socket(opts \\ []) do
    {:ok, pid} = MockSocket.start_link(opts)
    {:mock, pid}
  end

  describe "stream/5 — length framing" do
    test "streams body of known length verbatim" do
      from = socket()
      to = socket()
      MockSocket.push_recv(elem(from, 1), "hello world")

      assert {:ok, captured, leftover} =
               Http1BodyTee.stream(from, to, {:length, 11}, {:memory, 1024}, [])

      assert MockSocket.sent(elem(to, 1)) == "hello world"
      assert captured == "hello world"
      assert leftover == <<>>
    end

    test "returns prefix leftover beyond content-length as `leftover`" do
      from = socket()
      to = socket()
      # No socket data — body fits entirely in the prefix, plus pipelined next-request bytes.
      assert {:ok, captured, leftover} =
               Http1BodyTee.stream(from, to, {:length, 5}, {:memory, 1024},
                 initial_data: "abcdeNEXT_REQUEST_LINE\r\n"
               )

      assert MockSocket.sent(elem(to, 1)) == "abcde"
      assert captured == "abcde"
      assert leftover == "NEXT_REQUEST_LINE\r\n"
    end

    test "no_body framing returns initial_data as leftover" do
      from = socket()
      to = socket()
      assert {:ok, nil, <<>>} = Http1BodyTee.stream(from, to, :no_body, :discard, [])
      assert MockSocket.sent(elem(to, 1)) == ""

      assert {:ok, nil, "GET /next HTTP/1.1\r\n"} =
               Http1BodyTee.stream(from, to, :no_body, :discard,
                 initial_data: "GET /next HTTP/1.1\r\n"
               )
    end
  end

  describe "stream/5 — chunked framing" do
    test "streams chunked body with chunk extensions preserved" do
      from = socket()
      to = socket()
      body = "5\r\nhello\r\n6;ext=1\r\n world\r\n0\r\n\r\n"
      MockSocket.push_recv(elem(from, 1), body)
      assert {:ok, _captured, <<>>} = Http1BodyTee.stream(from, to, :chunked, :discard, [])
      sent = MockSocket.sent(elem(to, 1))
      assert sent == body
    end

    test "chunked leftover beyond final chunk goes to leftover" do
      from = socket()
      to = socket()
      body = "5\r\nhello\r\n0\r\n\r\nGET /next HTTP/1.1\r\n"

      assert {:ok, _captured, leftover} =
               Http1BodyTee.stream(from, to, :chunked, :discard, initial_data: body)

      assert leftover == "GET /next HTTP/1.1\r\n"
    end
  end

  describe "stream/5 — capture target" do
    test "memory capture respects max_bytes (truncates capture, full forward)" do
      from = socket()
      to = socket()
      MockSocket.push_recv(elem(from, 1), String.duplicate("a", 100))

      assert {:ok, captured, _leftover} =
               Http1BodyTee.stream(from, to, {:length, 100}, {:memory, 10}, [])

      assert byte_size(captured) == 10
      assert MockSocket.sent(elem(to, 1)) == String.duplicate("a", 100)
    end

    test "file capture writes full body to disk" do
      path =
        Path.join(System.tmp_dir!(), "byte_faithful_tee_#{System.unique_integer([:positive])}")

      from = socket()
      to = socket()
      MockSocket.push_recv(elem(from, 1), "abcdef")

      try do
        assert {:ok, ^path, _leftover} =
                 Http1BodyTee.stream(from, to, {:length, 6}, {:file, path}, [])

        assert File.read!(path) == "abcdef"
      after
        File.rm(path)
      end
    end

    test ":discard does not capture" do
      from = socket()
      to = socket()
      MockSocket.push_recv(elem(from, 1), "abc")
      assert {:ok, nil, <<>>} = Http1BodyTee.stream(from, to, {:length, 3}, :discard, [])
    end
  end

  describe "stream/5 — backpressure" do
    test "writer-blocked send pauses the reader" do
      from = socket()
      to = socket(send_delay: 50)
      MockSocket.push_recv(elem(from, 1), String.duplicate("x", 1000))
      t0 = System.monotonic_time(:millisecond)
      assert {:ok, _, _} = Http1BodyTee.stream(from, to, {:length, 1000}, :discard, [])
      elapsed = System.monotonic_time(:millisecond) - t0
      # If reader didn't pause for sender, this would finish well below 50ms.
      assert elapsed >= 50
    end
  end

  describe "stream/5 — errors" do
    test "errors propagate when from-socket closes early" do
      from = socket()
      to = socket()
      MockSocket.close_recv(elem(from, 1))
      assert {:error, _} = Http1BodyTee.stream(from, to, {:length, 10}, :discard, [])
    end
  end

  describe "stream/5 — inspection buffer" do
    alias ReactiveProxy.Proxy.Streaming.InspectionBuffer

    test "length-framed body feeds every byte into the inspection buffer" do
      from = socket()
      to = socket()
      MockSocket.push_recv(elem(from, 1), "hello world")

      buf = InspectionBuffer.allocate(1024, :identity, [])

      assert {:ok, _captured, _leftover, buf_after} =
               Http1BodyTee.stream(from, to, {:length, 11}, :discard, inspection_buffer: buf)

      assert {:ok, "hello world"} = InspectionBuffer.complete(buf_after)
    end

    test "chunked body feeds only chunk-body bytes (not framing) into inspection buffer" do
      from = socket()
      to = socket()
      # 5\r\nhello\r\n6\r\n world\r\n0\r\n\r\n  → decoded body is "hello world"
      MockSocket.push_recv(elem(from, 1), "5\r\nhello\r\n6\r\n world\r\n0\r\n\r\n")

      buf = InspectionBuffer.allocate(1024, :identity, [])

      assert {:ok, _captured, _leftover, buf_after} =
               Http1BodyTee.stream(from, to, :chunked, :discard, inspection_buffer: buf)

      assert {:ok, "hello world"} = InspectionBuffer.complete(buf_after)
    end

    test "no_body returns 4-tuple when inspection_buffer opt provided" do
      from = socket()
      to = socket()
      buf = InspectionBuffer.allocate(1024, :identity, [])

      assert {:ok, nil, <<>>, ^buf} =
               Http1BodyTee.stream(from, to, :no_body, :discard, inspection_buffer: buf)
    end

    test "passing inspection_buffer: nil returns 4-tuple with nil buffer" do
      from = socket()
      to = socket()
      MockSocket.push_recv(elem(from, 1), "abc")

      assert {:ok, _captured, _leftover, nil} =
               Http1BodyTee.stream(from, to, {:length, 3}, :discard, inspection_buffer: nil)
    end

    test "absent inspection_buffer opt preserves the legacy 3-tuple return" do
      from = socket()
      to = socket()
      MockSocket.push_recv(elem(from, 1), "abc")

      assert {:ok, _captured, _leftover} =
               Http1BodyTee.stream(from, to, {:length, 3}, :discard, [])
    end

    test "over-cap inspection buffer transitions to :over_cap and skip telemetry" do
      from = socket()
      to = socket()
      MockSocket.push_recv(elem(from, 1), String.duplicate("x", 100))

      # Cap is 10 — feeding 100 bytes flips to :over_cap.
      buf = InspectionBuffer.allocate(10, :identity, [])

      assert {:ok, _captured, _leftover, buf_after} =
               Http1BodyTee.stream(from, to, {:length, 100}, :discard, inspection_buffer: buf)

      assert {:skip, :over_cap} = InspectionBuffer.complete(buf_after)
      # Forward path is unaffected — all 100 bytes hit upstream.
      assert byte_size(MockSocket.sent(elem(to, 1))) == 100
    end
  end
end
