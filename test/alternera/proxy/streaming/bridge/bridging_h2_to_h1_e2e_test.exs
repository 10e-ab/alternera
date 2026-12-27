defmodule Alternera.Proxy.Streaming.Bridge.BridgingH2ToH1E2ETest do
  @moduledoc """
  End-to-end test for the H2-in/H1-out bridge through `H2HolderCodec`
  + `H2ToH1Translator` + real Bandit HTTP/1.1 upstream.

  Combines coverage of T030 (basic happy path), T031 (bridge policy
  refusal), and T033 (mock-served exchange short-circuits before bridge),
  using the same loopback-pair pattern as `h2_holder_codec_test.exs`.

  T032 (backpressure under load) is a load-time concern; covered by
  T036/T037 load tests rather than here.
  """

  use ExUnit.Case, async: true
  import Bitwise

  alias Alternera.Proxy.Streaming.{
    H2FrameRouter,
    H2HolderCodec,
    H2HolderRegistry,
    H2HpackCodecPair
  }

  setup do
    # The request path reads settings/pipelines and the dial gets recorded.
    # Private ownership: the module is async. The codec runs in the test's
    # tree (`spawn_link_in_tree/1`), and the translator and any holder take
    # on its `$callers`, so the connections and the `ScopedEnv` override
    # below reach them.
    Alternera.TestHelpers.checkout_proxy_repos!(shared: false)

    # The tenant ids are fresh UUIDs (or a tenant of the test's own), so the
    # codec falls back to this value (read through `ScopedEnv`).
    Alternera.ScopedEnv.put_test_override(:streaming_bridge_h2_to_h1, true)

    # The codec also opens holder state in some code paths; no holder is
    # shared with another test, so stop the ones this test opened.
    test_pid = self()
    on_exit(fn -> stop_own_holders(test_pid) end)
    :ok
  end

  defp stop_own_holders(test_pid) do
    H2HolderRegistry
    |> Registry.select([{{:_, :"$1", :_}, [], [:"$1"]}])
    |> Enum.filter(&(test_pid in Alternera.ScopedEnv.callers_of(&1)))
    |> Enum.each(fn pid ->
      try do
        GenServer.stop(pid, :normal, 1_000)
      catch
        :exit, _ -> :ok
      end
    end)
  end

  # Attaches `handler_id` to `events` for the events this test's processes
  # emit: the handler runs in the emitting process (the codec or the
  # translator, both in the test's tree) and sees every test's.
  defp attach_own(handler_id, events, fun) do
    test_pid = self()

    :telemetry.attach_many(
      handler_id,
      events,
      fn event, measurements, metadata, _ ->
        if test_pid in Alternera.ScopedEnv.caller_chain(),
          do: send(test_pid, fun.(event, measurements, metadata))
      end,
      nil
    )

    on_exit(fn -> :telemetry.detach(handler_id) end)
  end

  defmodule EchoPlug do
    @behaviour Plug

    @impl Plug
    def init(opts), do: opts

    @impl Plug
    def call(conn, _opts) do
      {:ok, body, conn} = Plug.Conn.read_body(conn, length: 1_000_000)

      conn
      |> Plug.Conn.put_resp_content_type("text/plain")
      |> Plug.Conn.put_resp_header("x-method", conn.method)
      |> Plug.Conn.put_resp_header("x-path", conn.request_path)
      |> Plug.Conn.send_resp(200, "h1-upstream-echoed:" <> body)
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

  defp loopback_pair do
    {:ok, listener} = :gen_tcp.listen(0, [:binary, active: false, reuseaddr: true])
    {:ok, port} = :inet.port(listener)

    parent = self()
    ref = make_ref()

    spawn(fn ->
      {:ok, sock} = :gen_tcp.accept(listener, 1_000)
      :gen_tcp.close(listener)
      :ok = :gen_tcp.controlling_process(sock, parent)
      send(parent, {ref, sock})
    end)

    {:ok, client} = :gen_tcp.connect({127, 0, 0, 1}, port, [:binary, active: false])

    server =
      receive do
        {^ref, s} -> s
      after
        2_000 -> raise "loopback accept timeout"
      end

    {client, server}
  end

  defp encode_frame(type, flags, stream_id, payload) do
    length = byte_size(payload)
    <<length::24, type::8, flags::8, 0::1, stream_id::31, payload::binary>>
  end

  defp peer_state, do: %{router: H2FrameRouter.new(), pending: []}

  defp recv_one_frame(_sock, %{pending: [frame | rest]} = ps) do
    {frame, %{ps | pending: rest}}
  end

  defp recv_one_frame(sock, %{pending: []} = ps) do
    case :gen_tcp.recv(sock, 0, 5_000) do
      {:ok, bytes} ->
        case H2FrameRouter.feed(ps.router, bytes) do
          {:ok, frames, router} ->
            case frames do
              [f | rest] -> {f, %{ps | router: router, pending: rest}}
              [] -> recv_one_frame(sock, %{ps | router: router})
            end

          err ->
            raise "frame parse failed: #{inspect(err)}"
        end

      err ->
        raise "frame recv failed: #{inspect(err)}"
    end
  end

  # Read the next *content* frame (HEADERS/DATA/…), transparently skipping the
  # connection-management control frames a compliant peer may interleave at any
  # time: SETTINGS (the codec re-advertises MAX_CONCURRENT_STREAMS whenever the
  # shared StreamBudget changes — which happens under full-suite load when other
  # H2 tests churn the budget), WINDOW_UPDATE, and PING. Without this, a stray
  # SETTINGS landing between request and response makes the strict
  # `{{:headers, ...}, ps} = recv_one_frame(...)` matches flake.
  defp recv_content_frame(sock, ps) do
    case recv_one_frame(sock, ps) do
      {{:settings, _ack, _}, ps} -> recv_content_frame(sock, ps)
      {{:window_update, _sid, _}, ps} -> recv_content_frame(sock, ps)
      {{:ping, _ack, _}, ps} -> recv_content_frame(sock, ps)
      other -> other
    end
  end

  defp drain_body(sock, ps, sid, acc) do
    {frame, ps} = recv_one_frame(sock, ps)

    case frame do
      {:data, ^sid, true, payload, _} -> acc <> payload
      {:data, ^sid, false, payload, _} -> drain_body(sock, ps, sid, acc <> payload)
      _other -> drain_body(sock, ps, sid, acc)
    end
  end

  defp setup_codec_connection(upstream_port, opts) do
    {test_sock, codec_sock} = loopback_pair()
    parent = self()

    codec_pid =
      Alternera.TestHelpers.spawn_link_in_tree(fn ->
        receive do
          :start ->
            result = H2HolderCodec.handle_connection(codec_sock, opts)
            send(parent, {:codec_done, result})
        end
      end)

    :ok = :gen_tcp.controlling_process(codec_sock, codec_pid)
    send(codec_pid, :start)

    ps = peer_state()
    # Drain codec's initial SETTINGS + WINDOW_UPDATE.
    {{:settings, false, _}, ps} = recv_one_frame(test_sock, ps)
    {{:window_update, 0, _}, ps} = recv_one_frame(test_sock, ps)

    :ok = :gen_tcp.send(test_sock, encode_frame(0x4, 0, 0, <<>>))
    :ok = :gen_tcp.send(test_sock, encode_frame(0x4, 0x1, 0, <<>>))
    {{:settings, true, []}, ps} = recv_one_frame(test_sock, ps)

    {test_sock, codec_pid, ps, upstream_port}
  end

  describe "T030 — H2-in/H1-out basic happy path" do
    test "GET request bridges to H1 upstream and response flows back over H2" do
      Process.flag(:trap_exit, true)
      {bandit_sup, upstream_port} = start_bandit()

      on_exit(fn ->
        if Process.alive?(bandit_sup) do
          try do
            Supervisor.stop(bandit_sup, :normal, 1_000)
          catch
            :exit, _ -> :ok
          end
        end
      end)

      {test_sock, _codec_pid, ps, _} =
        setup_codec_connection(upstream_port,
          tenant_id: Ecto.UUID.generate(),
          client_ip: "127.0.0.1",
          upstream_scheme: :http,
          idle_timeout_ms: 10_000
        )

      client_hpack = H2HpackCodecPair.new(4096, 4096)

      request_headers = [
        {":method", "GET"},
        {":scheme", "http"},
        {":authority", "127.0.0.1:#{upstream_port}"},
        {":path", "/bridged-get"}
      ]

      {:ok, header_block, _} = H2HpackCodecPair.encode(client_hpack, request_headers)

      :ok =
        :gen_tcp.send(
          test_sock,
          encode_frame(0x1, 0x1 ||| 0x4, 1, header_block)
        )

      # Response HEADERS on stream 1
      {{:headers, 1, _end?, true, response_block}, ps} = recv_content_frame(test_sock, ps)

      {:ok, decoded, _} =
        H2HpackCodecPair.decode(H2HpackCodecPair.new(4096, 4096), response_block)

      status =
        Enum.find_value(decoded, fn
          {":status", v} -> v
          _ -> nil
        end)

      assert status == "200"
      assert Enum.any?(decoded, fn {k, v} -> k == "x-method" and v == "GET" end)
      assert Enum.any?(decoded, fn {k, v} -> k == "x-path" and v == "/bridged-get" end)

      body = drain_body(test_sock, ps, 1, "")
      assert body == "h1-upstream-echoed:"

      :gen_tcp.close(test_sock)
      assert_receive {:codec_done, {:ok, summary}}, 5_000
      assert summary.streams_total == 1
    end

    test "POST request body flows verbatim through bridge to H1 upstream" do
      Process.flag(:trap_exit, true)
      {bandit_sup, upstream_port} = start_bandit()

      on_exit(fn ->
        if Process.alive?(bandit_sup) do
          try do
            Supervisor.stop(bandit_sup, :normal, 1_000)
          catch
            :exit, _ -> :ok
          end
        end
      end)

      {test_sock, _codec_pid, ps, _} =
        setup_codec_connection(upstream_port,
          tenant_id: Ecto.UUID.generate(),
          client_ip: "127.0.0.1",
          upstream_scheme: :http,
          idle_timeout_ms: 10_000
        )

      client_hpack = H2HpackCodecPair.new(4096, 4096)

      request_headers = [
        {":method", "POST"},
        {":scheme", "http"},
        {":authority", "127.0.0.1:#{upstream_port}"},
        {":path", "/bridged-post"},
        {"content-type", "text/plain"}
      ]

      {:ok, header_block, _} = H2HpackCodecPair.encode(client_hpack, request_headers)

      # HEADERS without END_STREAM (body follows).
      :ok = :gen_tcp.send(test_sock, encode_frame(0x1, 0x4, 1, header_block))
      :ok = :gen_tcp.send(test_sock, encode_frame(0x0, 0, 1, "hello "))
      :ok = :gen_tcp.send(test_sock, encode_frame(0x0, 0x1, 1, "bridge"))

      {{:headers, 1, _end?, true, response_block}, ps} = recv_content_frame(test_sock, ps)

      {:ok, decoded, _} =
        H2HpackCodecPair.decode(H2HpackCodecPair.new(4096, 4096), response_block)

      assert {":status", "200"} in decoded
      body = drain_body(test_sock, ps, 1, "")
      assert body == "h1-upstream-echoed:hello bridge"

      :gen_tcp.close(test_sock)
      assert_receive {:codec_done, {:ok, _summary}}, 5_000
    end
  end

  describe "T031 — bridge policy refusal" do
    test "bridge policy :same_only refuses H2→H1 with 502 response, no upstream contact" do
      Process.flag(:trap_exit, true)
      {bandit_sup, upstream_port} = start_bandit()

      on_exit(fn ->
        if Process.alive?(bandit_sup) do
          try do
            Supervisor.stop(bandit_sup, :normal, 1_000)
          catch
            :exit, _ -> :ok
          end
        end
      end)

      # Subscribe to bridge :refused telemetry
      attach_own({__MODULE__, make_ref()}, [[:alternera, :streaming, :bridge, :refused]], fn
        _event, _measurements, metadata -> {:bridge_refused, metadata}
      end)

      {test_sock, _codec_pid, ps, _} =
        setup_codec_connection(upstream_port,
          tenant_id: Ecto.UUID.generate(),
          client_ip: "127.0.0.1",
          upstream_scheme: :http,
          idle_timeout_ms: 10_000,
          bridge_opts: [
            allowed_outbound_protocols_set: MapSet.new([:http1, :https1, :h2c, :h2]),
            protocol_bridging: :same_only
          ]
        )

      client_hpack = H2HpackCodecPair.new(4096, 4096)

      request_headers = [
        {":method", "GET"},
        {":scheme", "http"},
        {":authority", "127.0.0.1:#{upstream_port}"},
        {":path", "/refused"}
      ]

      {:ok, header_block, _} = H2HpackCodecPair.encode(client_hpack, request_headers)

      :ok =
        :gen_tcp.send(test_sock, encode_frame(0x1, 0x1 ||| 0x4, 1, header_block))

      # Expect 502 response (HEADERS + DATA with bridge_not_allowed)
      {{:headers, 1, _end?, true, response_block}, ps} = recv_content_frame(test_sock, ps)

      {:ok, decoded, _} =
        H2HpackCodecPair.decode(H2HpackCodecPair.new(4096, 4096), response_block)

      status =
        Enum.find_value(decoded, fn
          {":status", v} -> v
          _ -> nil
        end)

      assert status == "502", "expected 502, got #{inspect(decoded)}"

      # Drain the body DATA frame
      {{:data, 1, true, body, _}, _ps} = recv_content_frame(test_sock, ps)
      assert body =~ "bridge_not_allowed"

      # Telemetry must have fired
      assert_receive {:bridge_refused, metadata}, 1_000
      assert metadata.bridge_key == :h2c_http1
      assert metadata.reason == :bridge_not_allowed

      :gen_tcp.close(test_sock)
      assert_receive {:codec_done, _}, 5_000
    end
  end

  defmodule CookieEchoPlug do
    @behaviour Plug

    @impl Plug
    def init(opts), do: opts

    @impl Plug
    def call(conn, _opts) do
      {:ok, _body, conn} = Plug.Conn.read_body(conn, length: 1_000_000)
      cookies = Plug.Conn.get_req_header(conn, "cookie")

      conn
      |> Plug.Conn.put_resp_content_type("text/plain")
      |> Plug.Conn.put_resp_header("x-cookie-count", to_string(length(cookies)))
      |> Plug.Conn.put_resp_header("x-cookie-value", List.first(cookies) || "")
      |> Plug.Conn.send_resp(200, "ok")
    end
  end

  defp start_bandit_with(plug) do
    {:ok, pid} =
      Bandit.start_link(
        plug: plug,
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

  describe "RFC 7540 §8.1.2.5 — cookie coalescing on H2→H1" do
    # Regression for a customer OAuth-callback 500: the H2 inbound
    # split `Cookie` into 3 HPACK entries for compression, the bridge
    # forwarded them as 3 separate `cookie:` H1 header lines, and the
    # upstream's strict sticky-session ingress parsed only the first → missing
    # `session=...` and `XSRF-TOKEN=...` → 500 on `/redirect?code=...`.
    # The fix concatenates with `; ` so the upstream sees a single
    # Cookie header with all values.
    test "multiple H2 cookie headers arrive at H1 upstream as one `; `-joined header" do
      Process.flag(:trap_exit, true)
      {bandit_sup, upstream_port} = start_bandit_with(CookieEchoPlug)

      on_exit(fn ->
        if Process.alive?(bandit_sup) do
          try do
            Supervisor.stop(bandit_sup, :normal, 1_000)
          catch
            :exit, _ -> :ok
          end
        end
      end)

      {test_sock, _codec_pid, ps, _} =
        setup_codec_connection(upstream_port,
          tenant_id: Ecto.UUID.generate(),
          client_ip: "127.0.0.1",
          upstream_scheme: :http,
          idle_timeout_ms: 10_000
        )

      client_hpack = H2HpackCodecPair.new(4096, 4096)

      request_headers = [
        {":method", "GET"},
        {":scheme", "http"},
        {":authority", "127.0.0.1:#{upstream_port}"},
        {":path", "/oauth/callback"},
        {"cookie", "app-sticky=abc|def"},
        {"cookie", "XSRF-TOKEN=token-uuid"},
        {"cookie", "session=opaque-jwt"}
      ]

      {:ok, header_block, _} = H2HpackCodecPair.encode(client_hpack, request_headers)

      :ok =
        :gen_tcp.send(test_sock, encode_frame(0x1, 0x1 ||| 0x4, 1, header_block))

      {{:headers, 1, _end?, true, response_block}, _ps} = recv_content_frame(test_sock, ps)

      {:ok, decoded, _} =
        H2HpackCodecPair.decode(H2HpackCodecPair.new(4096, 4096), response_block)

      cookie_count =
        Enum.find_value(decoded, fn
          {"x-cookie-count", v} -> v
          _ -> nil
        end)

      cookie_value =
        Enum.find_value(decoded, fn
          {"x-cookie-value", v} -> v
          _ -> nil
        end)

      assert cookie_count == "1",
             "Bridge must coalesce H2 cookie headers; upstream saw #{cookie_count} cookie headers"

      assert cookie_value ==
               "app-sticky=abc|def; XSRF-TOKEN=token-uuid; session=opaque-jwt",
             "Coalesced cookie value must use `; ` separator in original order; got: #{inspect(cookie_value)}"

      :gen_tcp.close(test_sock)
      assert_receive {:codec_done, _}, 5_000
    end
  end

  defmodule HugeBodyPlug do
    @behaviour Plug

    @impl Plug
    def init(opts), do: opts

    @impl Plug
    def call(conn, _opts) do
      # 4 MiB — larger than the W2 response-side high-water mark (1 MiB), so a
      # client that withholds WINDOW_UPDATE forces the codec's send queue past
      # the high-water and triggers `:flow_paused` to the bridge translator.
      body = :binary.copy(<<"z">>, 4 * 1024 * 1024)

      conn
      |> Plug.Conn.put_resp_content_type("application/octet-stream")
      |> Plug.Conn.send_resp(200, body)
    end
  end

  defmodule LargeBodyPlug do
    @behaviour Plug

    @impl Plug
    def init(opts), do: opts

    @impl Plug
    def call(conn, _opts) do
      # 100 KiB — exceeds the default H2 SETTINGS_MAX_FRAME_SIZE (16384)
      # by 6x. Without the codec's split, a single oversized DATA frame
      # triggers Chrome's FRAME_SIZE_ERROR connection abort.
      body = :binary.copy(<<"x">>, 100 * 1024)

      conn
      |> Plug.Conn.put_resp_content_type("application/octet-stream")
      |> Plug.Conn.send_resp(200, body)
    end
  end

  defp collect_data_frames(sock, ps, sid, acc) do
    {frame, ps} = recv_one_frame(sock, ps)

    case frame do
      {:data, ^sid, true, payload, _} ->
        {Enum.reverse([byte_size(payload) | acc]), ps}

      {:data, ^sid, false, payload, _} ->
        # Act like a real H2 client: replenish both connection and
        # per-stream windows so the codec's send-side flow control
        # keeps draining. Without these the codec correctly stalls
        # after ~65 KiB (RFC 7540 default INITIAL_WINDOW_SIZE).
        bytes = byte_size(payload)
        :ok = :gen_tcp.send(sock, encode_frame(0x8, 0, 0, <<0::1, bytes::31>>))
        :ok = :gen_tcp.send(sock, encode_frame(0x8, 0, sid, <<0::1, bytes::31>>))
        collect_data_frames(sock, ps, sid, [bytes | acc])

      _other ->
        collect_data_frames(sock, ps, sid, acc)
    end
  end

  describe "H2 frame-size constraint — SETTINGS_MAX_FRAME_SIZE compliance" do
    # Regression for the Chrome H2 connection abort: the bridge used to
    # forward H1 body chunks (up to 64 KiB) as single DATA frames. The
    # H2 default SETTINGS_MAX_FRAME_SIZE is 16384; anything larger is a
    # FRAME_SIZE_ERROR connection-level abort. Chrome detected this on
    # the first oversized asset (e.g. main.js) and tore down the
    # connection, cascading every parallel in-flight request to
    # `inbound send failed: :closed`.
    test "100 KiB body is split into ≤16 KiB DATA frames" do
      Process.flag(:trap_exit, true)
      {bandit_sup, upstream_port} = start_bandit_with(LargeBodyPlug)

      on_exit(fn ->
        if Process.alive?(bandit_sup) do
          try do
            Supervisor.stop(bandit_sup, :normal, 1_000)
          catch
            :exit, _ -> :ok
          end
        end
      end)

      {test_sock, _codec_pid, ps, _} =
        setup_codec_connection(upstream_port,
          tenant_id: Ecto.UUID.generate(),
          client_ip: "127.0.0.1",
          upstream_scheme: :http,
          idle_timeout_ms: 10_000
        )

      client_hpack = H2HpackCodecPair.new(4096, 4096)

      request_headers = [
        {":method", "GET"},
        {":scheme", "http"},
        {":authority", "127.0.0.1:#{upstream_port}"},
        {":path", "/big-asset"}
      ]

      {:ok, header_block, _} = H2HpackCodecPair.encode(client_hpack, request_headers)

      :ok =
        :gen_tcp.send(test_sock, encode_frame(0x1, 0x1 ||| 0x4, 1, header_block))

      # Response HEADERS
      {{:headers, 1, _end?, true, _response_block}, ps} = recv_content_frame(test_sock, ps)

      # Collect every DATA frame and assert each fits the default
      # SETTINGS_MAX_FRAME_SIZE budget.
      {frame_sizes, _ps} = collect_data_frames(test_sock, ps, 1, [])

      assert Enum.sum(frame_sizes) == 100 * 1024,
             "Total DATA bytes must equal upstream body size; got #{Enum.sum(frame_sizes)}"

      oversized = Enum.filter(frame_sizes, fn n -> n > 16_384 end)

      assert oversized == [],
             "Every DATA frame must be ≤ SETTINGS_MAX_FRAME_SIZE default (16384). " <>
               "Oversized frames: #{inspect(oversized)}"

      # Sanity: we expect roughly 100KiB/16KiB ≈ 7 frames.
      assert length(frame_sizes) >= 7,
             "Expected at least 7 DATA frames for 100KiB body; got #{length(frame_sizes)}"

      :gen_tcp.close(test_sock)
      assert_receive {:codec_done, _}, 5_000
    end

    test "peer-advertised SETTINGS_MAX_FRAME_SIZE > 16 KiB widens DATA frame split" do
      Process.flag(:trap_exit, true)
      {bandit_sup, upstream_port} = start_bandit_with(LargeBodyPlug)

      on_exit(fn ->
        if Process.alive?(bandit_sup) do
          try do
            Supervisor.stop(bandit_sup, :normal, 1_000)
          catch
            :exit, _ -> :ok
          end
        end
      end)

      {test_sock, codec_sock} = loopback_pair()
      parent = self()

      codec_pid =
        Alternera.TestHelpers.spawn_link_in_tree(fn ->
          receive do
            :start ->
              result =
                H2HolderCodec.handle_connection(codec_sock,
                  tenant_id: Ecto.UUID.generate(),
                  client_ip: "127.0.0.1",
                  upstream_scheme: :http,
                  idle_timeout_ms: 10_000
                )

              send(parent, {:codec_done, result})
          end
        end)

      :ok = :gen_tcp.controlling_process(codec_sock, codec_pid)
      send(codec_pid, :start)

      # The codec will send DATA frames up to 32 KiB — bump our local
      # parser's accept cap to match the value we're about to advertise.
      ps = %{router: %H2FrameRouter{max_frame_size: 32_768}, pending: []}
      {{:settings, false, _}, ps} = recv_one_frame(test_sock, ps)
      {{:window_update, 0, _}, ps} = recv_one_frame(test_sock, ps)

      # Advertise SETTINGS_MAX_FRAME_SIZE = 32 KiB in our SETTINGS.
      # The codec should adopt this and split DATA at 32 KiB instead
      # of the RFC 7540 floor of 16 KiB.
      settings_payload = <<0x5::16, 32_768::32>>
      :ok = :gen_tcp.send(test_sock, encode_frame(0x4, 0, 0, settings_payload))
      :ok = :gen_tcp.send(test_sock, encode_frame(0x4, 0x1, 0, <<>>))
      {{:settings, true, []}, ps} = recv_one_frame(test_sock, ps)

      client_hpack = H2HpackCodecPair.new(4096, 4096)

      request_headers = [
        {":method", "GET"},
        {":scheme", "http"},
        {":authority", "127.0.0.1:#{upstream_port}"},
        {":path", "/big-asset"}
      ]

      {:ok, header_block, _} = H2HpackCodecPair.encode(client_hpack, request_headers)
      :ok = :gen_tcp.send(test_sock, encode_frame(0x1, 0x1 ||| 0x4, 1, header_block))

      {{:headers, 1, _end?, true, _response_block}, ps} = recv_content_frame(test_sock, ps)

      {frame_sizes, _ps} = collect_data_frames(test_sock, ps, 1, [])

      assert Enum.sum(frame_sizes) == 100 * 1024,
             "Total DATA bytes must equal upstream body size; got #{Enum.sum(frame_sizes)}"

      # All frames must still respect the peer's advertised cap.
      oversized = Enum.filter(frame_sizes, fn n -> n > 32_768 end)

      assert oversized == [],
             "Every DATA frame must be ≤ peer-advertised SETTINGS_MAX_FRAME_SIZE (32768). " <>
               "Oversized frames: #{inspect(oversized)}"

      # At least one frame should USE the wider cap (i.e. exceed the
      # RFC floor of 16384), proving the codec actually adopted the
      # peer's value instead of staying at the floor.
      wide = Enum.filter(frame_sizes, fn n -> n > 16_384 end)

      assert wide != [],
             "Expected at least one DATA frame > 16 KiB after peer advertised " <>
               "SETTINGS_MAX_FRAME_SIZE=32768; got sizes #{inspect(frame_sizes)}"

      :gen_tcp.close(test_sock)
      assert_receive {:codec_done, _}, 5_000
    end
  end

  describe "H2 send-side flow control — codec gates DATA on peer windows" do
    # Regression for unconditional DATA emission: bridge translator
    # produces bytes from H1 which has no flow control, so without
    # consume_send/3 gating the codec could overflow the peer's
    # connection / stream send windows. Verifies that when the client
    # withholds WINDOW_UPDATE, the codec stalls; when WINDOW_UPDATE
    # arrives, queued bytes drain.
    test "withholding WINDOW_UPDATE stalls stream at initial window; UPDATE resumes drain" do
      Process.flag(:trap_exit, true)
      {bandit_sup, upstream_port} = start_bandit_with(LargeBodyPlug)

      on_exit(fn ->
        if Process.alive?(bandit_sup) do
          try do
            Supervisor.stop(bandit_sup, :normal, 1_000)
          catch
            :exit, _ -> :ok
          end
        end
      end)

      {test_sock, _codec_pid, ps, _} =
        setup_codec_connection(upstream_port,
          tenant_id: Ecto.UUID.generate(),
          client_ip: "127.0.0.1",
          upstream_scheme: :http,
          idle_timeout_ms: 30_000
        )

      client_hpack = H2HpackCodecPair.new(4096, 4096)

      request_headers = [
        {":method", "GET"},
        {":scheme", "http"},
        {":authority", "127.0.0.1:#{upstream_port}"},
        {":path", "/big-asset"}
      ]

      {:ok, header_block, _} = H2HpackCodecPair.encode(client_hpack, request_headers)
      :ok = :gen_tcp.send(test_sock, encode_frame(0x1, 0x1 ||| 0x4, 1, header_block))

      {{:headers, 1, _end?, true, _response_block}, ps} = recv_content_frame(test_sock, ps)

      # Drain DATA frames without ever sending WINDOW_UPDATE. The
      # codec's initial connection-send + stream-send windows are
      # both 65,535 (RFC 7540 default); once they're exhausted the
      # remaining body sits in the codec's pending_send queue. The codec
      # fills the window to its last byte, so the burst is read up to that
      # count without waiting for silence; the 100 ms quiet window after it
      # is only for bytes past the window. The upstream sent the whole
      # 100 KiB at once on loopback, so a codec that ignored the window would
      # send the excess right behind the first 64 KiB, not 100 ms later.
      {window_bytes, ps} = drain_data_to_target(test_sock, ps, 1, 65_535)
      {past_window_sizes, ps} = drain_until_idle(test_sock, ps, 1, [], 100)

      total_first = window_bytes + Enum.sum(past_window_sizes)

      assert total_first <= 65_535,
             "Without WINDOW_UPDATE the codec must not exceed the default " <>
               "INITIAL_WINDOW_SIZE (65535); got #{total_first} bytes"

      assert total_first > 0, "Expected at least some bytes before the stall"

      # Now replenish both connection + stream windows by the
      # remaining body size and verify the queued bytes drain.
      remaining = 100 * 1024 - total_first

      :ok = :gen_tcp.send(test_sock, encode_frame(0x8, 0, 0, <<0::1, remaining::31>>))
      :ok = :gen_tcp.send(test_sock, encode_frame(0x8, 0, 1, <<0::1, remaining::31>>))

      {rest_sizes, _ps} = collect_data_frames(test_sock, ps, 1, [])

      assert Enum.sum(rest_sizes) == remaining,
             "After WINDOW_UPDATE the codec must drain the remaining queued bytes " <>
               "(#{remaining}); got #{Enum.sum(rest_sizes)}"

      :gen_tcp.close(test_sock)
      assert_receive {:codec_done, _}, 5_000
    end
  end

  describe "W2 — H2→H1 response-side backpressure (pause/resume)" do
    test "slow client pauses the upstream read; full body still arrives intact" do
      Process.flag(:trap_exit, true)
      {bandit_sup, upstream_port} = start_bandit_with(HugeBodyPlug)

      on_exit(fn ->
        if Process.alive?(bandit_sup) do
          try do
            Supervisor.stop(bandit_sup, :normal, 1_000)
          catch
            :exit, _ -> :ok
          end
        end
      end)

      # Observe the backpressure edges via telemetry (the codec is a plain
      # receive loop, not a GenServer, so :sys.get_state can't inspect it).
      attach_own(
        {:w2_flow, make_ref()},
        [
          [:alternera, :streaming, :bridge, :flow_paused],
          [:alternera, :streaming, :bridge, :flow_resumed]
        ],
        fn event, meas, _meta -> {:flow_evt, List.last(event), meas} end
      )

      {test_sock, _codec_pid, ps, _} =
        setup_codec_connection(upstream_port,
          tenant_id: Ecto.UUID.generate(),
          client_ip: "127.0.0.1",
          upstream_scheme: :http,
          idle_timeout_ms: 30_000
        )

      client_hpack = H2HpackCodecPair.new(4096, 4096)

      request_headers = [
        {":method", "GET"},
        {":scheme", "http"},
        {":authority", "127.0.0.1:#{upstream_port}"},
        {":path", "/huge"}
      ]

      {:ok, header_block, _} = H2HpackCodecPair.encode(client_hpack, request_headers)
      :ok = :gen_tcp.send(test_sock, encode_frame(0x1, 0x1 ||| 0x4, 1, header_block))

      {{:headers, 1, _end?, true, _block}, ps} = recv_content_frame(test_sock, ps)

      # We deliberately do NOT replenish the client's send window yet. The codec
      # sends the client's initial 64 KiB window worth into the socket (H2 flow
      # control is consumed on send, so this happens whether or not we read the
      # bytes off the socket) then stalls. The translator keeps reading the 4 MiB
      # upstream body into pending_send until it crosses the 1 MiB high-water, at
      # which point the codec emits :flow_paused and the translator stops
      # reading — pending is bounded, NOT the whole 4 MiB.
      assert_receive {:flow_evt, :flow_paused, %{queued_bytes: q}}, 2_000
      assert q > 1 * 1024 * 1024

      # Grant generous connection+stream windows so the codec can drain the whole
      # body, then read to the KNOWN 4 MiB target. Reading pulls the translator's
      # pending_send below the low-water mark, which fires :flow_resumed and lets
      # it finish the upstream read. Draining to an exact byte target (rather
      # than waiting for the socket to fall idle) removes all per-drain
      # idle-timeout dead time AND the flake where a late chunk riding a separate
      # recv batch was mistaken for end-of-body.
      grant = 4 * 1024 * 1024 + 65_535
      :ok = :gen_tcp.send(test_sock, encode_frame(0x8, 0, 0, <<0::1, grant::31>>))
      :ok = :gen_tcp.send(test_sock, encode_frame(0x8, 0, 1, <<0::1, grant::31>>))

      {total, _ps} = drain_data_to_target(test_sock, ps, 1, 4 * 1024 * 1024)

      # Resume MUST have fired at least once (proof the cycle recovered).
      assert_receive {:flow_evt, :flow_resumed, _}, 2_000

      assert total == 4 * 1024 * 1024,
             "full 4 MiB body must arrive intact through pause/resume; got #{total}"

      :gen_tcp.close(test_sock)
      assert_receive {:codec_done, _}, 5_000
    end
  end

  # Read DATA payload bytes for `sid` until `target` bytes have arrived, then
  # return. Unlike drain_until_idle/5 this never waits for the socket to fall
  # silent — it returns the instant the known target is reached, so there is no
  # per-call idle-timeout dead time and no risk of a late chunk (one riding a
  # separate recv batch) being mistaken for end-of-body. The recv timeout is
  # only a generous safety net that a healthy transfer never hits.
  defp drain_data_to_target(sock, ps, sid, target, got \\ 0)

  defp drain_data_to_target(_sock, ps, _sid, target, got) when got >= target do
    {got, ps}
  end

  defp drain_data_to_target(sock, %{pending: [frame | rest]} = ps, sid, target, got) do
    got =
      case frame do
        {:data, ^sid, _end?, payload, _} -> got + byte_size(payload)
        _other -> got
      end

    drain_data_to_target(sock, %{ps | pending: rest}, sid, target, got)
  end

  defp drain_data_to_target(sock, %{pending: []} = ps, sid, target, got) do
    case :gen_tcp.recv(sock, 0, 5_000) do
      {:ok, bytes} ->
        case H2FrameRouter.feed(ps.router, bytes) do
          {:ok, frames, router} ->
            got =
              Enum.reduce(frames, got, fn
                {:data, ^sid, _end?, payload, _}, acc -> acc + byte_size(payload)
                _other, acc -> acc
              end)

            drain_data_to_target(sock, %{ps | router: router}, sid, target, got)

          err ->
            raise "frame parse failed: #{inspect(err)}"
        end

      {:error, reason} ->
        raise "drain_data_to_target recv failed after #{got}/#{target} bytes: #{inspect(reason)}"
    end
  end

  # Frames already parsed into `ps.pending` (a prior `recv_one_frame` batch
  # that pulled more than one frame off the socket — e.g. the response
  # HEADERS arriving in the same TCP segment as the first DATA frame) MUST be
  # consumed before touching the socket, or their bytes are silently dropped
  # from the count and the caller waits forever for bytes it already has.
  # This was a real flake: the W2 pause/resume test wedged whenever the
  # upstream's first body chunk rode the same recv batch as the HEADERS.
  defp drain_until_idle(sock, %{pending: [frame | rest]} = ps, sid, acc, idle_ms) do
    acc =
      case frame do
        {:data, ^sid, _end?, payload, _} -> [byte_size(payload) | acc]
        _other -> acc
      end

    drain_until_idle(sock, %{ps | pending: rest}, sid, acc, idle_ms)
  end

  defp drain_until_idle(sock, %{pending: []} = ps, sid, acc, idle_ms) do
    case :gen_tcp.recv(sock, 0, idle_ms) do
      {:ok, bytes} ->
        case H2FrameRouter.feed(ps.router, bytes) do
          {:ok, frames, router} ->
            ps = %{ps | router: router}

            acc =
              Enum.reduce(frames, acc, fn
                {:data, ^sid, _end?, payload, _}, acc -> [byte_size(payload) | acc]
                _other, acc -> acc
              end)

            drain_until_idle(sock, ps, sid, acc, idle_ms)

          err ->
            raise "frame parse failed: #{inspect(err)}"
        end

      {:error, :timeout} ->
        {Enum.reverse(acc), ps}

      {:error, reason} ->
        raise "drain_until_idle recv failed: #{inspect(reason)}"
    end
  end

  defmodule ChunkedResponsePlug do
    @behaviour Plug

    @impl Plug
    def init(opts), do: opts

    @impl Plug
    def call(conn, _opts) do
      # Force chunked transfer encoding via send_chunked + send_chunk.
      # Bandit will emit `Transfer-Encoding: chunked` over H1 with
      # framed body bytes.
      conn = Plug.Conn.send_chunked(conn, 200)
      {:ok, conn} = Plug.Conn.chunk(conn, "alpha-")
      {:ok, conn} = Plug.Conn.chunk(conn, "beta-")
      {:ok, conn} = Plug.Conn.chunk(conn, "gamma")
      conn
    end
  end

  describe "H1 chunked transfer-encoding — bridge unwraps before H2 DATA" do
    # Regression for the SPA-stalls-after-main-page bug: the bridge
    # used to forward chunked-framed bytes (`<size>\r\n<data>\r\n...0
    # \r\n\r\n`) verbatim as H2 DATA frames. H2 has no Transfer-Encoding
    # — Chrome saw the framing prefix on top of the gzip body, gunzip
    # failed, SPA crashed silently, no further fetches.
    test "chunked H1 response delivers decoded body bytes to H2 client" do
      Process.flag(:trap_exit, true)
      {bandit_sup, upstream_port} = start_bandit_with(ChunkedResponsePlug)

      on_exit(fn ->
        if Process.alive?(bandit_sup) do
          try do
            Supervisor.stop(bandit_sup, :normal, 1_000)
          catch
            :exit, _ -> :ok
          end
        end
      end)

      {test_sock, _codec_pid, ps, _} =
        setup_codec_connection(upstream_port,
          tenant_id: Ecto.UUID.generate(),
          client_ip: "127.0.0.1",
          upstream_scheme: :http,
          idle_timeout_ms: 10_000
        )

      client_hpack = H2HpackCodecPair.new(4096, 4096)

      request_headers = [
        {":method", "GET"},
        {":scheme", "http"},
        {":authority", "127.0.0.1:#{upstream_port}"},
        {":path", "/chunked"}
      ]

      {:ok, header_block, _} = H2HpackCodecPair.encode(client_hpack, request_headers)

      :ok =
        :gen_tcp.send(test_sock, encode_frame(0x1, 0x1 ||| 0x4, 1, header_block))

      # Response HEADERS — transfer-encoding MUST be stripped on the H2
      # side (RFC 7540 §8.1.2.2).
      {{:headers, 1, _end?, true, response_block}, ps} = recv_content_frame(test_sock, ps)

      {:ok, decoded, _} =
        H2HpackCodecPair.decode(H2HpackCodecPair.new(4096, 4096), response_block)

      header_names = Enum.map(decoded, fn {k, _} -> k end)

      refute "transfer-encoding" in header_names,
             "H2 response MUST NOT carry transfer-encoding (RFC 7540 §8.1.2.2). " <>
               "Headers: #{inspect(decoded)}"

      body = drain_body(test_sock, ps, 1, "")

      assert body == "alpha-beta-gamma",
             "H2 DATA body must be the unwrapped chunk content, not the chunked-framed " <>
               "wire bytes; got: #{inspect(body)}"

      :gen_tcp.close(test_sock)
      assert_receive {:codec_done, _}, 5_000
    end
  end

  describe "Expect: 100-continue — synthesized interim 1xx over H2" do
    test "client gets a 100 HEADERS before sending body, then the final 200" do
      Process.flag(:trap_exit, true)
      {bandit_sup, upstream_port} = start_bandit()

      on_exit(fn ->
        if Process.alive?(bandit_sup) do
          try do
            Supervisor.stop(bandit_sup, :normal, 1_000)
          catch
            :exit, _ -> :ok
          end
        end
      end)

      {test_sock, _codec_pid, ps, _} =
        setup_codec_connection(upstream_port,
          tenant_id: Ecto.UUID.generate(),
          client_ip: "127.0.0.1",
          upstream_scheme: :http,
          idle_timeout_ms: 10_000
        )

      client_hpack = H2HpackCodecPair.new(4096, 4096)
      # One decoder threaded through both response HEADERS frames (interim +
      # final) so any HPACK dynamic-table references resolve correctly.
      client_decoder = H2HpackCodecPair.new(4096, 4096)

      request_headers = [
        {":method", "POST"},
        {":scheme", "http"},
        {":authority", "127.0.0.1:#{upstream_port}"},
        {":path", "/bridged-expect"},
        {"content-type", "text/plain"},
        {"expect", "100-continue"}
      ]

      {:ok, header_block, _} = H2HpackCodecPair.encode(client_hpack, request_headers)

      # HEADERS without END_STREAM, then WITHHOLD the body — mimicking a strict
      # Expect: 100-continue client that waits for a 100 before sending DATA.
      :ok = :gen_tcp.send(test_sock, encode_frame(0x1, 0x4, 1, header_block))

      # The interim 100 HEADERS must arrive before we send any DATA — otherwise
      # the bridge would deadlock (it sends the body to H1 before reading the
      # response).
      {{:headers, 1, false, true, interim_block}, ps} = recv_content_frame(test_sock, ps)

      {:ok, interim_decoded, client_decoder} =
        H2HpackCodecPair.decode(client_decoder, interim_block)

      assert {":status", "100"} in interim_decoded

      # Now release the body, as a 100-continue client would after seeing 100.
      :ok = :gen_tcp.send(test_sock, encode_frame(0x0, 0x1, 1, "payload"))

      {{:headers, 1, _end?, true, final_block}, ps} = recv_content_frame(test_sock, ps)
      {:ok, final_decoded, _} = H2HpackCodecPair.decode(client_decoder, final_block)
      assert {":status", "200"} in final_decoded

      body = drain_body(test_sock, ps, 1, "")
      assert body == "h1-upstream-echoed:payload"

      :gen_tcp.close(test_sock)
      assert_receive {:codec_done, {:ok, _summary}}, 5_000
    end
  end

  defmodule EarlyHintsPlug do
    @behaviour Plug

    @impl Plug
    def init(opts), do: opts

    @impl Plug
    def call(conn, _opts) do
      # RFC 8297: emit a 103 Early Hints interim response before the final 200.
      conn = Plug.Conn.inform(conn, 103, [{"link", "</app.css>; rel=preload"}])
      Plug.Conn.send_resp(conn, 200, "final-body")
    end
  end

  describe "RFC 8297 — upstream 103 Early Hints forwarded over the bridge" do
    test "client receives a 103 interim HEADERS before the final 200" do
      Process.flag(:trap_exit, true)
      {bandit_sup, upstream_port} = start_bandit_with(EarlyHintsPlug)

      on_exit(fn ->
        if Process.alive?(bandit_sup) do
          try do
            Supervisor.stop(bandit_sup, :normal, 1_000)
          catch
            :exit, _ -> :ok
          end
        end
      end)

      {test_sock, _codec_pid, ps, _} =
        setup_codec_connection(upstream_port,
          tenant_id: Ecto.UUID.generate(),
          client_ip: "127.0.0.1",
          upstream_scheme: :http,
          idle_timeout_ms: 10_000
        )

      client_hpack = H2HpackCodecPair.new(4096, 4096)
      # One decoder threaded through both the interim 103 and the final 200
      # HEADERS frames so HPACK dynamic-table state resolves correctly.
      client_decoder = H2HpackCodecPair.new(4096, 4096)

      request_headers = [
        {":method", "GET"},
        {":scheme", "http"},
        {":authority", "127.0.0.1:#{upstream_port}"},
        {":path", "/early-hints"}
      ]

      {:ok, header_block, _} = H2HpackCodecPair.encode(client_hpack, request_headers)
      :ok = :gen_tcp.send(test_sock, encode_frame(0x1, 0x1 ||| 0x4, 1, header_block))

      # First response HEADERS on stream 1 = the forwarded 103 interim (no
      # END_STREAM — the final response still follows).
      {{:headers, 1, false, true, interim_block}, ps} = recv_content_frame(test_sock, ps)

      {:ok, interim_decoded, client_decoder} =
        H2HpackCodecPair.decode(client_decoder, interim_block)

      assert {":status", "103"} in interim_decoded
      assert Enum.any?(interim_decoded, fn {k, v} -> k == "link" and v =~ "rel=preload" end)

      # Then the final 200.
      {{:headers, 1, _end?, true, final_block}, ps} = recv_content_frame(test_sock, ps)
      {:ok, final_decoded, _} = H2HpackCodecPair.decode(client_decoder, final_block)
      assert {":status", "200"} in final_decoded

      body = drain_body(test_sock, ps, 1, "")
      assert body == "final-body"

      :gen_tcp.close(test_sock)
      assert_receive {:codec_done, {:ok, _summary}}, 5_000
    end
  end

  defmodule SlowPlug do
    @behaviour Plug

    # `test_pid` is told when a request holds the pool's worker.
    @impl Plug
    def init(test_pid), do: test_pid

    @impl Plug
    def call(conn, test_pid) do
      send(test_pid, {:slow_plug_called, conn.request_path})
      Process.sleep(4_000)
      Plug.Conn.send_resp(conn, 200, "slow")
    end
  end

  describe "a stream waiting for a pool worker" do
    # The translator sends the codec nothing while it waits for a worker, so
    # an idle timeout shorter than the checkout wait would close the
    # connection before the stream had its answer.
    test "keeps its quiet connection open until the checkout answers 503" do
      Process.flag(:trap_exit, true)
      {bandit_sup, upstream_port} = start_bandit_with({SlowPlug, self()})

      on_exit(fn ->
        if Process.alive?(bandit_sup) do
          try do
            Supervisor.stop(bandit_sup, :normal, 1_000)
          catch
            :exit, _ -> :ok
          end
        end
      end)

      # HTTP/1.1 upstreams only, so the stream takes the bridge.
      {:ok, tenant} =
        Alternera.TestHelpers.create_tenant(%{
          allowed_outbound_protocols: [:http1, :https1]
        })
        |> Ash.Changeset.for_update(:update_pool_settings, %{
          streaming_h1_pool_size: 1,
          http1_pool_timeout_ms: 2_500
        })
        |> Ash.update(authorize?: false)

      Alternera.SettingsCache.update_tenant_settings_sync(tenant.id, tenant)

      request = fn sock, path ->
        {:ok, block, _} =
          H2HpackCodecPair.encode(H2HpackCodecPair.new(4096, 4096), [
            {":method", "GET"},
            {":scheme", "http"},
            {":authority", "127.0.0.1:#{upstream_port}"},
            {":path", path}
          ])

        :ok = :gen_tcp.send(sock, encode_frame(0x1, 0x1 ||| 0x4, 1, block))
      end

      # The first connection's request holds the pool's one worker.
      {holder_sock, _holder_pid, _holder_ps, _} =
        setup_codec_connection(upstream_port,
          tenant_id: tenant.id,
          client_ip: "127.0.0.1",
          upstream_scheme: :http,
          idle_timeout_ms: 10_000
        )

      request.(holder_sock, "/holds-the-worker")
      assert_receive {:slow_plug_called, "/holds-the-worker"}, 5_000

      # The second waits 2.5 s for a worker on a connection that idles out
      # after 1 s without a message: long enough for a busy CI runner to send
      # the request in.
      {test_sock, _codec_pid, ps, _} =
        setup_codec_connection(upstream_port,
          tenant_id: tenant.id,
          client_ip: "127.0.0.1",
          upstream_scheme: :http,
          idle_timeout_ms: 1_000
        )

      request.(test_sock, "/waits")

      {{:headers, 1, _end?, true, response_block}, _ps} = recv_content_frame(test_sock, ps)

      {:ok, decoded, _} =
        H2HpackCodecPair.decode(H2HpackCodecPair.new(4096, 4096), response_block)

      assert {":status", "503"} in decoded
      assert Enum.any?(decoded, fn {k, _v} -> k == "retry-after" end)

      :gen_tcp.close(test_sock)
      :gen_tcp.close(holder_sock)
    end
  end
end
