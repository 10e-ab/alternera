defmodule ReactiveProxy.Proxy.Streaming.Bridge.H2ToH1TranslatorTest do
  @moduledoc """
  Contract test for `H2ToH1Translator` (feature 024 T021).

  Drives the translator against a real Bandit HTTP/1.1 upstream + a real
  `H1ConnectionPool`. The test process acts as the H2HolderCodec — it
  receives `{:translator, ref, event}` messages and asserts on them.
  """

  use ExUnit.Case, async: true

  alias ReactiveProxy.Proxy.Streaming.Bridge.H2ToH1Translator

  setup do
    # The request path reads settings/rules and the dial gets recorded; own
    # both sandbox connections so neither depends on another test's owner.
    ReactiveProxy.TestHelpers.checkout_proxy_repos!(shared: false)
  end

  defmodule EchoPlug do
    @behaviour Plug

    @impl Plug
    def init(opts), do: opts

    @impl Plug
    def call(conn, _opts) do
      {:ok, body, conn} = Plug.Conn.read_body(conn, length: 1_000_000)
      hdr = Plug.Conn.get_req_header(conn, "x-echo") |> List.first() || ""
      saw_expect = Plug.Conn.get_req_header(conn, "expect") |> Enum.join(",")

      saw_cl =
        case Plug.Conn.get_req_header(conn, "content-length") do
          [] -> "absent"
          values -> Enum.join(values, ",")
        end

      conn
      |> Plug.Conn.put_resp_content_type("text/plain")
      |> Plug.Conn.put_resp_header("x-method", conn.method)
      |> Plug.Conn.put_resp_header("x-path", conn.request_path)
      |> Plug.Conn.put_resp_header("x-echo-reply", hdr)
      |> Plug.Conn.put_resp_header("x-saw-expect", saw_expect)
      |> Plug.Conn.put_resp_header("x-saw-content-length", saw_cl)
      |> Plug.Conn.send_resp(200, "echo:" <> body)
    end
  end

  defp start_bandit do
    {:ok, pid} =
      Bandit.start_link(
        plug: EchoPlug,
        scheme: :http,
        port: 0,
        ip: {127, 0, 0, 1},
        thousand_island_options: [num_acceptors: 1]
      )

    listener_pid =
      Supervisor.which_children(pid)
      |> Enum.find_value(fn
        {:listener, p, _, _} -> p
        _ -> nil
      end) || raise "listener not found"

    {{_, port}, _} = {ThousandIsland.Listener.listener_info(listener_pid), nil}
    {pid, port}
  end

  # Collect events until a terminal (:exchange_done/:exchange_failed) arrives,
  # then return immediately. Returning on the terminal event — rather than
  # waiting for the mailbox to fall idle for the full `timeout_ms` — is what
  # keeps happy-path assertions from paying a needless multi-second wait; the
  # timeout only bounds how long we block for a terminal event that never comes
  # — so it is generous: a happy path pays nothing for it, while 2s was short
  # enough that a parallel run occasionally returned a list with no response
  # in it at all.
  defp wait_for_done(ref, timeout_ms \\ 8_000) do
    wait_for_done_loop(ref, [], timeout_ms)
  end

  defp wait_for_done_loop(ref, acc, timeout_ms) do
    receive do
      {:translator, ^ref, {:exchange_done, _, _} = event} -> Enum.reverse([event | acc])
      {:translator, ^ref, {:exchange_failed, _} = event} -> Enum.reverse([event | acc])
      {:translator, ^ref, event} -> wait_for_done_loop(ref, [event | acc], timeout_ms)
    after
      timeout_ms -> Enum.reverse(acc)
    end
  end

  describe "happy path — H2→H1 exchange" do
    test "GET request flows: HEADERS → upstream → response HEADERS+DATA back" do
      {_bandit, port} = start_bandit()

      decoded = [
        {":method", "GET"},
        {":scheme", "http"},
        {":authority", "127.0.0.1:#{port}"},
        {":path", "/bridge-get"},
        {"x-echo", "hello"}
      ]

      {:ok, handle} =
        H2ToH1Translator.start(
          self(),
          decoded,
          {"127.0.0.1", port, :http},
          tenant_id: Ecto.UUID.generate(),
          request_end_stream?: true
        )

      events = wait_for_done(handle.ref)

      [{:response_headers, h2_headers, _end?} | rest] = events
      assert {":status", "200"} in h2_headers
      assert Enum.any?(h2_headers, fn {k, v} -> k == "x-method" and v == "GET" end)
      assert Enum.any?(h2_headers, fn {k, v} -> k == "x-path" and v == "/bridge-get" end)
      assert Enum.any?(h2_headers, fn {k, v} -> k == "x-echo-reply" and v == "hello" end)

      data_chunks =
        rest
        |> Enum.filter(fn
          {:response_data, _, _} -> true
          _ -> false
        end)
        |> Enum.map(fn {:response_data, bytes, _} -> bytes end)

      body = IO.iodata_to_binary(data_chunks)
      assert body == "echo:"

      done_event = Enum.find(rest, fn e -> match?({:exchange_done, _, _}, e) end)
      assert {:exchange_done, 200, %{status: 200}} = done_event
    end

    test "bodyless GET gets no synthesized content-length: 0; bodyless POST keeps it (W8.15)" do
      # RFC 9110 §8.6: don't invent a Content-Length on requests whose
      # method doesn't anticipate a body — some origins 400 a GET with
      # CL:0 the client never sent.
      {_bandit, port} = start_bandit()

      run = fn method ->
        decoded = [
          {":method", method},
          {":scheme", "http"},
          {":authority", "127.0.0.1:#{port}"},
          {":path", "/cl-check"}
        ]

        {:ok, handle} =
          H2ToH1Translator.start(
            self(),
            decoded,
            {"127.0.0.1", port, :http},
            tenant_id: Ecto.UUID.generate(),
            request_end_stream?: true
          )

        events = wait_for_done(handle.ref)
        [{:response_headers, h2_headers, _} | _] = events

        Enum.find_value(h2_headers, fn
          {"x-saw-content-length", v} -> v
          _ -> nil
        end)
      end

      assert run.("GET") == "absent"
      assert run.("POST") == "0"
    end

    test "POST request body forwarded to upstream via chunked framing" do
      {_bandit, port} = start_bandit()

      decoded = [
        {":method", "POST"},
        {":scheme", "http"},
        {":authority", "127.0.0.1:#{port}"},
        {":path", "/bridge-post"},
        {"content-type", "text/plain"}
      ]

      {:ok, handle} =
        H2ToH1Translator.start(
          self(),
          decoded,
          {"127.0.0.1", port, :http},
          tenant_id: Ecto.UUID.generate(),
          request_end_stream?: false
        )

      # Feed two body chunks, then end_stream on an empty chunk.
      H2ToH1Translator.feed_body(handle, "hello, ", false)
      H2ToH1Translator.feed_body(handle, "world!", false)
      H2ToH1Translator.feed_body(handle, <<>>, true)

      events = wait_for_done(handle.ref)

      data_chunks =
        events
        |> Enum.filter(fn
          {:response_data, _, _} -> true
          _ -> false
        end)
        |> Enum.map(fn {:response_data, b, _} -> b end)

      body = IO.iodata_to_binary(data_chunks)
      # Upstream echoes the body back: "echo:hello, world!"
      assert body == "echo:hello, world!"

      done_event = Enum.find(events, fn e -> match?({:exchange_done, _, _}, e) end)
      assert {:exchange_done, 200, _} = done_event
    end

    test "Content-Length preserved when inbound provided it" do
      {_bandit, port} = start_bandit()

      decoded = [
        {":method", "POST"},
        {":scheme", "http"},
        {":authority", "127.0.0.1:#{port}"},
        {":path", "/bridge-cl"},
        {"content-length", "5"}
      ]

      {:ok, handle} =
        H2ToH1Translator.start(
          self(),
          decoded,
          {"127.0.0.1", port, :http},
          tenant_id: Ecto.UUID.generate(),
          request_end_stream?: false
        )

      H2ToH1Translator.feed_body(handle, "abcde", true)

      events = wait_for_done(handle.ref)
      done_event = Enum.find(events, fn e -> match?({:exchange_done, _, _}, e) end)
      assert {:exchange_done, 200, _} = done_event
    end

    test "malformed content-length value is re-framed as chunked (no CL:CL desync)" do
      {_bandit, port} = start_bandit()

      # `5, 10` passes validate_request_pseudo (no CR/LF/NUL) but would desync a
      # lenient H1 upstream if forwarded verbatim. The bridge must re-frame the
      # body as chunked instead, so the full body reaches the upstream cleanly.
      decoded = [
        {":method", "POST"},
        {":scheme", "http"},
        {":authority", "127.0.0.1:#{port}"},
        {":path", "/bridge-cl-smuggle"},
        {"content-type", "text/plain"},
        {"content-length", "5, 10"}
      ]

      {:ok, handle} =
        H2ToH1Translator.start(
          self(),
          decoded,
          {"127.0.0.1", port, :http},
          tenant_id: Ecto.UUID.generate(),
          request_end_stream?: false
        )

      H2ToH1Translator.feed_body(handle, "abcdefghij", true)

      events = wait_for_done(handle.ref)
      done_event = Enum.find(events, fn e -> match?({:exchange_done, _, _}, e) end)
      assert {:exchange_done, 200, _} = done_event

      body =
        events
        |> Enum.filter(&match?({:response_data, _, _}, &1))
        |> Enum.map(fn {:response_data, b, _} -> b end)
        |> IO.iodata_to_binary()

      assert body == "echo:abcdefghij"
    end
  end

  describe "Expect: 100-continue" do
    test "synthesizes 100 BEFORE the body and strips Expect from the H1 head" do
      {_bandit, port} = start_bandit()

      decoded = [
        {":method", "POST"},
        {":scheme", "http"},
        {":authority", "127.0.0.1:#{port}"},
        {":path", "/bridge-expect"},
        {"content-type", "text/plain"},
        {"expect", "100-continue"}
      ]

      {:ok, handle} =
        H2ToH1Translator.start(
          self(),
          decoded,
          {"127.0.0.1", port, :http},
          tenant_id: Ecto.UUID.generate(),
          request_end_stream?: false
        )

      # The interim 100 MUST arrive before we feed any body — a withholding
      # client would otherwise deadlock waiting for it.
      assert_receive {:translator, ref, {:interim_response, [{":status", "100"}]}}, 2_000
      assert ref == handle.ref

      # Now release the body, as a 100-continue client would after seeing 100.
      H2ToH1Translator.feed_body(handle, "payload", true)

      events = wait_for_done(handle.ref)

      headers =
        Enum.find_value(events, fn
          {:response_headers, h, _} -> h
          _ -> nil
        end)

      assert {":status", "200"} in headers
      # Expect was stripped: the upstream echoes back an empty x-saw-expect.
      assert {"x-saw-expect", ""} in headers

      body =
        events
        |> Enum.filter(&match?({:response_data, _, _}, &1))
        |> Enum.map(fn {:response_data, b, _} -> b end)
        |> IO.iodata_to_binary()

      assert body == "echo:payload"
    end

    test "no interim 100 when the request carries no Expect header" do
      {_bandit, port} = start_bandit()

      decoded = [
        {":method", "POST"},
        {":scheme", "http"},
        {":authority", "127.0.0.1:#{port}"},
        {":path", "/bridge-no-expect"},
        {"content-type", "text/plain"}
      ]

      {:ok, handle} =
        H2ToH1Translator.start(
          self(),
          decoded,
          {"127.0.0.1", port, :http},
          tenant_id: Ecto.UUID.generate(),
          request_end_stream?: false
        )

      H2ToH1Translator.feed_body(handle, "x", true)
      events = wait_for_done(handle.ref)

      refute Enum.any?(events, &match?({:interim_response, _}, &1))
    end

    test "no interim 100 for a bodyless (end_stream) request even with Expect" do
      {_bandit, port} = start_bandit()

      decoded = [
        {":method", "POST"},
        {":scheme", "http"},
        {":authority", "127.0.0.1:#{port}"},
        {":path", "/bridge-expect-nobody"},
        {"expect", "100-continue"}
      ]

      {:ok, handle} =
        H2ToH1Translator.start(
          self(),
          decoded,
          {"127.0.0.1", port, :http},
          tenant_id: Ecto.UUID.generate(),
          request_end_stream?: true
        )

      events = wait_for_done(handle.ref)

      refute Enum.any?(events, &match?({:interim_response, _}, &1))
      # Expect is still stripped from the bodyless request.
      headers =
        Enum.find_value(events, fn
          {:response_headers, h, _} -> h
          _ -> nil
        end)

      assert {"x-saw-expect", ""} in headers
    end
  end

  describe "abort" do
    test "RST_STREAM mid-upload surfaces as :exchange_failed (not a status-0 success)" do
      {_bandit, port} = start_bandit()

      decoded = [
        {":method", "POST"},
        {":scheme", "http"},
        {":authority", "127.0.0.1:#{port}"},
        {":path", "/bridge-abort"},
        {"content-type", "text/plain"}
      ]

      {:ok, handle} =
        H2ToH1Translator.start(
          self(),
          decoded,
          {"127.0.0.1", port, :http},
          tenant_id: Ecto.UUID.generate(),
          request_end_stream?: false
        )

      # Abort before sending any body (inbound H2 stream reset mid-upload).
      H2ToH1Translator.abort(handle)

      events = wait_for_done(handle.ref)

      assert Enum.any?(events, &match?({:exchange_failed, :aborted}, &1))
      refute Enum.any?(events, &match?({:exchange_done, _, _}, &1))
    end
  end

  describe "Content-Length body-size validation" do
    test "body shorter than Content-Length → exchange_failed (no upstream desync)" do
      {_bandit, port} = start_bandit()

      decoded = [
        {":method", "POST"},
        {":scheme", "http"},
        {":authority", "127.0.0.1:#{port}"},
        {":path", "/bridge-cl-short"},
        {"content-type", "text/plain"},
        {"content-length", "10"}
      ]

      {:ok, handle} =
        H2ToH1Translator.start(
          self(),
          decoded,
          {"127.0.0.1", port, :http},
          tenant_id: Ecto.UUID.generate(),
          request_end_stream?: false
        )

      # Declared 10 bytes, send only 5 then END_STREAM.
      H2ToH1Translator.feed_body(handle, "short", true)

      events = wait_for_done(handle.ref)

      assert Enum.any?(
               events,
               &match?({:exchange_failed, {:content_length_underflow, 10, 5}}, &1)
             )

      refute Enum.any?(events, &match?({:exchange_done, _, _}, &1))
    end

    test "body longer than Content-Length → exchange_failed (smuggling guard)" do
      {_bandit, port} = start_bandit()

      decoded = [
        {":method", "POST"},
        {":scheme", "http"},
        {":authority", "127.0.0.1:#{port}"},
        {":path", "/bridge-cl-long"},
        {"content-type", "text/plain"},
        {"content-length", "5"}
      ]

      {:ok, handle} =
        H2ToH1Translator.start(
          self(),
          decoded,
          {"127.0.0.1", port, :http},
          tenant_id: Ecto.UUID.generate(),
          request_end_stream?: false
        )

      # Declared 5 bytes, stream 10 — the overflow must be refused before it
      # reaches the upstream.
      H2ToH1Translator.feed_body(handle, "0123456789", false)

      events = wait_for_done(handle.ref)

      assert Enum.any?(
               events,
               &match?({:exchange_failed, {:content_length_overflow, 5, 10}}, &1)
             )

      refute Enum.any?(events, &match?({:exchange_done, _, _}, &1))
    end
  end

  describe "request-body idle timeout — empty-DATA drip guard" do
    test "empty DATA no-op frames do not reset the request-body idle timeout" do
      {_bandit, port} = start_bandit()

      decoded = [
        {":method", "POST"},
        {":scheme", "http"},
        {":authority", "127.0.0.1:#{port}"},
        {":path", "/bridge-drip"},
        {"content-type", "text/plain"}
      ]

      {:ok, handle} =
        H2ToH1Translator.start(
          self(),
          decoded,
          {"127.0.0.1", port, :http},
          tenant_id: Ecto.UUID.generate(),
          request_end_stream?: false,
          recv_timeout_ms: 400
        )

      ref = handle.ref

      # Drip zero-length, non-final DATA frames every 100ms (< the 400ms idle
      # timeout) for 4s — longer than the assert window. With the fix these make
      # no request-body progress and never advance the idle deadline, so the
      # exchange idle-times-out ~400ms after loop entry. Pre-fix, each empty
      # frame reset the `after` timer and the exchange stayed alive for the whole
      # drip (unbounded hold of the H1 pool worker).
      drip =
        ReactiveProxy.TestHelpers.spawn_in_tree(fn ->
          Enum.each(1..40, fn _ ->
            H2ToH1Translator.feed_body(handle, <<>>, false)
            Process.sleep(100)
          end)
        end)

      assert_receive {:translator, ^ref, {:exchange_failed, :inbound_body_timeout}}, 2_000

      Process.exit(drip, :kill)
    end
  end

  describe "request-body rate floor (BodyRateFloor) — one-byte drip guard" do
    defp drip_headers(port) do
      [
        {":method", "POST"},
        {":scheme", "http"},
        {":authority", "127.0.0.1:#{port}"},
        {":path", "/bridge-rate-floor"},
        {"content-type", "text/plain"}
      ]
    end

    # One real byte every `every_ms`, `count` times, then END_STREAM.
    defp drip_bytes(handle, every_ms, count) do
      ReactiveProxy.TestHelpers.spawn_in_tree(fn ->
        Enum.each(1..count, fn _ ->
          H2ToH1Translator.feed_body(handle, "a", false)
          Process.sleep(every_ms)
        end)

        H2ToH1Translator.feed_body(handle, <<>>, true)
      end)
    end

    test "a real byte inside every idle window no longer buys a fresh window" do
      {_bandit, port} = start_bandit()

      # Idle 400ms; a floor high enough that one byte is worth ~0ms. The drip
      # lands a byte every 250ms — always inside the idle window — so the old
      # idle-only guard would have kept the H1 pool worker forever. Now the
      # floor refuses it at the first idle window, labelled as a drip.
      {:ok, handle} =
        H2ToH1Translator.start(
          self(),
          drip_headers(port),
          {"127.0.0.1", port, :http},
          tenant_id: Ecto.UUID.generate(),
          request_end_stream?: false,
          recv_timeout_ms: 400,
          min_body_rate_bytes_per_sec: 1_000_000
        )

      ref = handle.ref
      drip = drip_bytes(handle, 250, 40)

      assert_receive {:translator, ^ref, {:exchange_failed, :inbound_body_too_slow}}, 2_000
      refute_received {:translator, ^ref, {:exchange_done, _, _}}

      Process.exit(drip, :kill)
    end

    test "0 disables the floor — the same drip completes under the idle bound alone" do
      {_bandit, port} = start_bandit()

      {:ok, handle} =
        H2ToH1Translator.start(
          self(),
          drip_headers(port),
          {"127.0.0.1", port, :http},
          tenant_id: Ecto.UUID.generate(),
          request_end_stream?: false,
          # 4× the 250ms drip interval, so a sleep overrunning on a loaded
          # machine does not trip the idle bound (it did at 400ms), while the
          # 8-byte, 2s drip still outlasts one window: it completes only if
          # each byte moves the deadline on.
          recv_timeout_ms: 1_000,
          min_body_rate_bytes_per_sec: 0
        )

      ref = handle.ref
      _drip = drip_bytes(handle, 250, 8)

      events = wait_for_done(ref, 4_000)
      assert {:exchange_done, 200, _} = List.last(events)
      refute Enum.any?(events, &match?({:exchange_failed, _}, &1))
    end

    test "a slow upload ABOVE the floor is untouched" do
      {_bandit, port} = start_bandit()

      # 1 byte / 250ms = 4 B/s against a 2 B/s floor: each byte is worth 500ms
      # of deadline, more than the 250ms it took to arrive.
      {:ok, handle} =
        H2ToH1Translator.start(
          self(),
          drip_headers(port),
          {"127.0.0.1", port, :http},
          tenant_id: Ecto.UUID.generate(),
          request_end_stream?: false,
          # 4× the 250ms drip interval, so a sleep overrunning on a loaded
          # machine does not trip the idle bound (it did at 400ms), while the
          # 8-byte, 2s drip still outlasts one window: it completes only if
          # each byte moves the deadline on.
          recv_timeout_ms: 1_000,
          min_body_rate_bytes_per_sec: 2
        )

      ref = handle.ref
      _drip = drip_bytes(handle, 250, 8)

      events = wait_for_done(ref, 4_000)
      assert {:exchange_done, 200, _} = List.last(events)
    end
  end
end
