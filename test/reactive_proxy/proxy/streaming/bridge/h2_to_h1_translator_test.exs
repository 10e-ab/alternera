defmodule ReactiveProxy.Proxy.Streaming.Bridge.H2ToH1TranslatorTest do
  @moduledoc """
  Contract test for `H2ToH1Translator` (feature 024 T021).

  Drives the translator against a real Bandit HTTP/1.1 upstream + a real
  `H1ConnectionPool`. The test process acts as the H2HolderCodec — it
  receives `{:translator, ref, event}` messages and asserts on them.
  """

  use ExUnit.Case, async: false

  alias ReactiveProxy.Proxy.Streaming.Bridge.H2ToH1Translator

  defmodule EchoPlug do
    @behaviour Plug

    @impl Plug
    def init(opts), do: opts

    @impl Plug
    def call(conn, _opts) do
      {:ok, body, conn} = Plug.Conn.read_body(conn, length: 1_000_000)
      hdr = Plug.Conn.get_req_header(conn, "x-echo") |> List.first() || ""

      conn
      |> Plug.Conn.put_resp_content_type("text/plain")
      |> Plug.Conn.put_resp_header("x-method", conn.method)
      |> Plug.Conn.put_resp_header("x-path", conn.request_path)
      |> Plug.Conn.put_resp_header("x-echo-reply", hdr)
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

  defp drain_events(ref, timeout_ms \\ 2_000) do
    drain_events_loop(ref, [], timeout_ms)
  end

  defp drain_events_loop(ref, acc, timeout_ms) do
    receive do
      {:translator, ^ref, event} -> drain_events_loop(ref, [event | acc], timeout_ms)
    after
      timeout_ms -> Enum.reverse(acc)
    end
  end

  defp wait_for_done(ref, timeout_ms \\ 2_000) do
    events = drain_events(ref, timeout_ms)

    done? =
      Enum.any?(events, fn
        {:exchange_done, _, _} -> true
        {:exchange_failed, _} -> true
        _ -> false
      end)

    if done?, do: events, else: events ++ wait_for_done(ref, timeout_ms)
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
          tenant_id: "tenant-bridge",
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
          tenant_id: "tenant-bridge",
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
          tenant_id: "tenant-bridge",
          request_end_stream?: false
        )

      H2ToH1Translator.feed_body(handle, "abcde", true)

      events = wait_for_done(handle.ref)
      done_event = Enum.find(events, fn e -> match?({:exchange_done, _, _}, e) end)
      assert {:exchange_done, 200, _} = done_event
    end
  end
end
