defmodule ReactiveProxy.Proxy.Streaming.Http1BodyTeePreBufferTest do
  # async: false because tests call `InspectionBuffer.complete/1` which
  # fires global `:buffered`/`:skipped` telemetry events. The IB
  # idempotency test in `inspection_buffer_test.exs` attaches an
  # unfiltered handler and uses `refute_receive` — running async would
  # cross-pollute. Filtering by tenant_id in that test would be the
  # cleaner fix, but it's not in this commit's scope.
  use ExUnit.Case, async: false

  alias ReactiveProxy.Proxy.Streaming.Http1BodyTee
  alias ReactiveProxy.Proxy.Streaming.InspectionBuffer

  # Mock socket: blocking-recv from a queue, capturing sends. Same shape as
  # the existing Http1BodyTeeTest's MockSocket — duplicated here to keep
  # this test file self-contained (the module would otherwise need a
  # support helper).
  defmodule MockSocket do
    use GenServer

    def start_link, do: GenServer.start_link(__MODULE__, [])

    def push_recv(pid, bytes), do: GenServer.call(pid, {:push_recv, bytes})
    def close_recv(pid), do: GenServer.call(pid, :close_recv)

    @impl true
    def init(_),
      do: {:ok, %{recv_buf: <<>>, recv_waiters: :queue.new(), closed: false}}

    @impl true
    def handle_call({:push_recv, bytes}, _from, state) do
      state = %{state | recv_buf: state.recv_buf <> bytes}
      {:reply, :ok, drain(state)}
    end

    def handle_call(:close_recv, _from, state),
      do: {:reply, :ok, drain(%{state | closed: true})}

    def handle_call({:recv, len, _timeout}, from, state) do
      state = %{state | recv_waiters: :queue.in({from, len}, state.recv_waiters)}
      {:noreply, drain(state)}
    end

    defp drain(state) do
      case :queue.out(state.recv_waiters) do
        {{:value, {from, len}}, waiters} ->
          want = if len == 0, do: byte_size(state.recv_buf), else: len

          cond do
            want > 0 and byte_size(state.recv_buf) >= want ->
              <<chunk::binary-size(want), rest::binary>> = state.recv_buf
              GenServer.reply(from, {:ok, chunk})
              drain(%{state | recv_waiters: waiters, recv_buf: rest})

            state.closed ->
              GenServer.reply(from, {:error, :closed})
              drain(%{state | recv_waiters: waiters})

            true ->
              state
          end

        {:empty, _} ->
          state
      end
    end
  end

  defp socket do
    {:ok, pid} = MockSocket.start_link()
    {:mock, pid}
  end

  defp ib(cap), do: InspectionBuffer.allocate(cap, :identity, [])

  describe "pre_buffer/4 — length framing, full case" do
    test "captures body fully from socket bytes" do
      from = socket()
      MockSocket.push_recv(elem(from, 1), "hello world")
      buf = ib(1024)

      assert {:full, body, leftover, ib_after} =
               Http1BodyTee.pre_buffer(from, {:length, 11}, 1024, inspection_buffer: buf)

      assert body == "hello world"
      assert leftover == <<>>
      assert {:ok, "hello world"} = InspectionBuffer.complete(ib_after)
    end

    test "captures body from initial_data only (no socket reads)" do
      from = socket()
      buf = ib(1024)

      assert {:full, body, leftover, ib_after} =
               Http1BodyTee.pre_buffer(from, {:length, 5}, 1024,
                 initial_data: "abcde",
                 inspection_buffer: buf
               )

      assert body == "abcde"
      assert leftover == <<>>
      assert {:ok, "abcde"} = InspectionBuffer.complete(ib_after)
    end

    test "returns prefix leftover beyond content-length as `leftover`" do
      from = socket()
      buf = ib(1024)

      assert {:full, body, leftover, ib_after} =
               Http1BodyTee.pre_buffer(from, {:length, 5}, 1024,
                 initial_data: "abcdeGET /next HTTP/1.1\r\n",
                 inspection_buffer: buf
               )

      assert body == "abcde"
      assert leftover == "GET /next HTTP/1.1\r\n"
      assert {:ok, "abcde"} = InspectionBuffer.complete(ib_after)
    end

    test "captures body that spans initial_data + socket reads" do
      from = socket()
      MockSocket.push_recv(elem(from, 1), "rest_of_body!")
      buf = ib(1024)

      assert {:full, body, <<>>, ib_after} =
               Http1BodyTee.pre_buffer(from, {:length, 26}, 1024,
                 initial_data: "head_of_body_",
                 inspection_buffer: buf
               )

      assert body == "head_of_body_rest_of_body!"
      assert byte_size(body) == 26
      assert {:ok, ^body} = InspectionBuffer.complete(ib_after)
    end

    test "n == cap is :full (boundary)" do
      from = socket()
      MockSocket.push_recv(elem(from, 1), String.duplicate("a", 100))
      buf = ib(100)

      assert {:full, body, <<>>, _ib} =
               Http1BodyTee.pre_buffer(from, {:length, 100}, 100, inspection_buffer: buf)

      assert byte_size(body) == 100
    end

    test "n == 0 is :full with empty body" do
      from = socket()
      buf = ib(1024)

      assert {:full, <<>>, "leftover", _ib} =
               Http1BodyTee.pre_buffer(from, {:length, 0}, 1024,
                 initial_data: "leftover",
                 inspection_buffer: buf
               )
    end

    test "works without an inspection_buffer" do
      from = socket()
      MockSocket.push_recv(elem(from, 1), "no-ib")

      assert {:full, "no-ib", <<>>, nil} =
               Http1BodyTee.pre_buffer(from, {:length, 5}, 1024, [])
    end

    test "propagates inbound recv error" do
      from = socket()
      MockSocket.close_recv(elem(from, 1))
      buf = ib(1024)

      assert {:error, {:inbound_recv_failed, :closed}} =
               Http1BodyTee.pre_buffer(from, {:length, 10}, 1024, inspection_buffer: buf)
    end
  end

  describe "pre_buffer/4 — length framing, over-cap case" do
    test "captures exactly cap bytes when n > cap (all from socket)" do
      from = socket()
      MockSocket.push_recv(elem(from, 1), String.duplicate("x", 200))
      buf = ib(50)

      assert {:over_cap, prefix, leftover, ib_after, resume} =
               Http1BodyTee.pre_buffer(from, {:length, 200}, 50, inspection_buffer: buf)

      assert byte_size(prefix) == 50
      assert prefix == String.duplicate("x", 50)
      assert leftover == <<>>
      assert resume == {:length, 150}
      # IB transitions to over_cap when decoded_size hits cap.
      assert {:skip, :over_cap} = InspectionBuffer.complete(ib_after)
    end

    test "splits prefix when initial_data already has >= cap bytes" do
      from = socket()
      buf = ib(10)
      # initial_data has body bytes (50 of 100) plus next-request bytes.
      # n=100, cap=10: capture first 10, leftover = body-continuation +
      # next-request bytes (40 + "NEXT").
      assert {:over_cap, prefix, leftover, _ib, resume} =
               Http1BodyTee.pre_buffer(from, {:length, 100}, 10,
                 initial_data: String.duplicate("a", 50) <> "NEXT",
                 inspection_buffer: buf
               )

      assert prefix == String.duplicate("a", 10)
      assert leftover == String.duplicate("a", 40) <> "NEXT"
      assert resume == {:length, 90}
    end

    test "captures across initial_data + socket reads when initial_data < cap" do
      from = socket()
      MockSocket.push_recv(elem(from, 1), String.duplicate("y", 100))
      buf = ib(60)

      assert {:over_cap, prefix, <<>>, _ib, {:length, 90}} =
               Http1BodyTee.pre_buffer(from, {:length, 150}, 60,
                 initial_data: String.duplicate("y", 20),
                 inspection_buffer: buf
               )

      assert byte_size(prefix) == 60
      assert prefix == String.duplicate("y", 60)
    end
  end

  describe "pre_buffer/4 — chunked framing, full case" do
    test "captures single chunk + terminator byte-faithfully" do
      from = socket()
      body = "5\r\nhello\r\n0\r\n\r\n"
      MockSocket.push_recv(elem(from, 1), body)
      buf = ib(1024)

      assert {:full, captured, <<>>, ib_after} =
               Http1BodyTee.pre_buffer(from, :chunked, 1024, inspection_buffer: buf)

      assert captured == body
      # IB sees DECODED bytes only (no framing).
      assert {:ok, "hello"} = InspectionBuffer.complete(ib_after)
    end

    test "captures multiple chunks byte-faithfully and decodes for IB" do
      from = socket()
      body = "5\r\nhello\r\n6\r\n world\r\n0\r\n\r\n"
      MockSocket.push_recv(elem(from, 1), body)
      buf = ib(1024)

      assert {:full, captured, <<>>, ib_after} =
               Http1BodyTee.pre_buffer(from, :chunked, 1024, inspection_buffer: buf)

      assert captured == body
      assert {:ok, "hello world"} = InspectionBuffer.complete(ib_after)
    end

    test "preserves chunk extensions in byte-faithful capture" do
      from = socket()
      body = "5;ext=1\r\nhello\r\n0\r\n\r\n"
      MockSocket.push_recv(elem(from, 1), body)
      buf = ib(1024)

      assert {:full, captured, <<>>, ib_after} =
               Http1BodyTee.pre_buffer(from, :chunked, 1024, inspection_buffer: buf)

      assert captured == body
      assert {:ok, "hello"} = InspectionBuffer.complete(ib_after)
    end

    test "captures trailers byte-faithfully" do
      from = socket()
      body = "5\r\nhello\r\n0\r\nX-Trailer: foo\r\n\r\n"
      MockSocket.push_recv(elem(from, 1), body)
      buf = ib(1024)

      assert {:full, captured, <<>>, ib_after} =
               Http1BodyTee.pre_buffer(from, :chunked, 1024, inspection_buffer: buf)

      assert captured == body
      assert {:ok, "hello"} = InspectionBuffer.complete(ib_after)
    end

    test "returns leftover bytes after terminator (pipelined next request)" do
      # Leftover comes from `initial_data` only. Bytes that arrive on the
      # socket *after* the terminator stay buffered on the socket — the
      # next request iteration reads them directly. The `:prefixed`
      # virtual socket lets us return un-consumed prefix bytes as leftover
      # from `initial_data`.
      from = socket()
      body = "5\r\nhello\r\n0\r\n\r\nGET /next HTTP/1.1\r\n"
      buf = ib(1024)

      assert {:full, captured, "GET /next HTTP/1.1\r\n", _ib} =
               Http1BodyTee.pre_buffer(from, :chunked, 1024,
                 initial_data: body,
                 inspection_buffer: buf
               )

      assert captured == "5\r\nhello\r\n0\r\n\r\n"
    end

    test "captures body fully from initial_data without socket reads" do
      from = socket()
      body = "5\r\nhello\r\n0\r\n\r\n"
      buf = ib(1024)

      assert {:full, captured, <<>>, ib_after} =
               Http1BodyTee.pre_buffer(from, :chunked, 1024,
                 initial_data: body,
                 inspection_buffer: buf
               )

      assert captured == body
      assert {:ok, "hello"} = InspectionBuffer.complete(ib_after)
    end
  end

  describe "pre_buffer/4 — chunked framing, over-cap case" do
    test "stops after the chunk that pushes decoded total over cap" do
      from = socket()
      # Three 50-byte chunks; cap = 100. After chunk 2, decoded = 100,
      # IB transitions to :over_cap and we stop without reading chunk 3.
      chunk1 = "32\r\n" <> String.duplicate("a", 50) <> "\r\n"
      chunk2 = "32\r\n" <> String.duplicate("b", 50) <> "\r\n"
      chunk3 = "32\r\n" <> String.duplicate("c", 50) <> "\r\n"
      body = chunk1 <> chunk2 <> chunk3 <> "0\r\n\r\n"
      MockSocket.push_recv(elem(from, 1), body)
      buf = ib(100)

      assert {:over_cap, captured, leftover, ib_after, :chunked} =
               Http1BodyTee.pre_buffer(from, :chunked, 100, inspection_buffer: buf)

      assert captured == chunk1 <> chunk2
      # leftover is whatever remained in our prefix when we stopped —
      # any pre-buffered next bytes that weren't consumed by reads.
      # Here the body lived in initial_data via push_recv; leftover is
      # the bytes still in the socket queue (since reads only take what
      # they ask for, the rest stays on the socket, not the prefix).
      assert leftover == <<>>
      assert {:skip, :over_cap} = InspectionBuffer.complete(ib_after)
    end

    test "overshoot is bounded by chunk size" do
      from = socket()
      # cap = 50, single chunk of 100 bytes. After chunk, decoded = 100,
      # over cap by 50 (chunk_size = 100). Captured includes the full
      # chunk's framing + body + CRLF.
      chunk = "64\r\n" <> String.duplicate("x", 100) <> "\r\n"
      body = chunk <> "0\r\n\r\n"
      MockSocket.push_recv(elem(from, 1), body)
      buf = ib(50)

      assert {:over_cap, captured, _leftover, _ib, :chunked} =
               Http1BodyTee.pre_buffer(from, :chunked, 50, inspection_buffer: buf)

      assert captured == chunk
    end

    test "chunked-over-cap returns leftover from initial_data past stop point" do
      from = socket()
      # All bytes in initial_data; pre_buffer reads them via the prefixed
      # virtual socket. After stopping, anything still in the prefix is
      # body-continuation bytes returned as leftover.
      chunk1 = "32\r\n" <> String.duplicate("a", 50) <> "\r\n"
      chunk2 = "32\r\n" <> String.duplicate("b", 50) <> "\r\n"
      remaining_body = "10\r\n" <> String.duplicate("c", 16) <> "\r\n0\r\n\r\n"
      buf = ib(100)

      assert {:over_cap, captured, leftover, _ib, :chunked} =
               Http1BodyTee.pre_buffer(from, :chunked, 100,
                 initial_data: chunk1 <> chunk2 <> remaining_body,
                 inspection_buffer: buf
               )

      assert captured == chunk1 <> chunk2
      assert leftover == remaining_body
    end
  end
end
