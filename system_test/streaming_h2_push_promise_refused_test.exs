Code.require_file("system_test/support/system_test_bootstrap.ex")
Code.require_file("system_test/support/streaming_raw_upstream_helper.ex")
Code.require_file("system_test/support/h2_capture_upstream.ex")
Code.require_file("system_test/support/remote_telemetry.ex")
AlterneraProxy.SystemTest.Bootstrap.start()

ExUnit.start(autorun: false)

defmodule AlterneraProxy.SystemTest.StreamingH2PushPromiseRefusedTest do
  @moduledoc """
  T024 — Acceptance Scenario 9 (spec § 023-streaming-proxy, FR-011).

  Upstream sends a `PUSH_PROMISE` on an HTTP/2 connection. The proxy refuses
  the promise with `RST_STREAM(REFUSED_STREAM=0x7)` targeting the *promised*
  stream id (RFC 7540 §8.2), emits the
  `[:alternera_proxy, :streaming, :h2, :push_promise, :refused]` telemetry
  event, and the originating request stream completes normally.

  Implementation lives in `H2ConnectionHolder.handle_frame({:push_promise, ...})`.
  Drives an `H2CaptureUpstream` configured to inject a PUSH_PROMISE.
  """
  use ExUnit.Case, async: false

  @moduletag :system_test
  @moduletag :streaming

  alias AlterneraProxy.SystemTest.H2CaptureUpstream
  alias AlterneraProxy.SystemTest.RemoteTelemetry
  alias AlterneraProxy.SystemTest.SystemTestHelper
  alias AlterneraProxy.SystemTest.TestIdentity

  @proxy_port String.to_integer(System.get_env("PROXY_PORT", "8888"))
  # Forward-proxy destination — honors PROXY_HOST for non-loopback targets (027)
  @proxy_host System.get_env("PROXY_HOST", "127.0.0.1")

  setup_all do
    {proxy_running, _phoenix_running} = SystemTestHelper.verify_services_running()
    unless proxy_running, do: raise("Proxy server must be running on port 8888")
    :ok
  end

  setup do
    tenant = SystemTestHelper.get_system_test_tenant()
    {:ok, _} = SystemTestHelper.update_tenant_ssl_skip_hosts(tenant, ["localhost"])
    {:ok, _} = SystemTestHelper.update_tenant_outbound_protocol(tenant, :http2)
    {:ok, _} = SystemTestHelper.update_tenant_inbound_protocol(tenant, :http2)

    on_exit(fn ->
      tenant = SystemTestHelper.get_system_test_tenant()
      SystemTestHelper.update_tenant_ssl_skip_hosts(tenant, [])
      SystemTestHelper.update_tenant_outbound_protocol(tenant, :http1)
      SystemTestHelper.update_tenant_inbound_protocol(tenant, :http1)
    end)

    :ok
  end

  test "upstream PUSH_PROMISE is refused with RST_STREAM(REFUSED_STREAM); original stream completes" do
    {upstream_port, server_task} =
      H2CaptureUpstream.start(
        n_streams: 1,
        tls: true,
        cn: "localhost",
        idle_timeout: 3_000,
        push_promise: %{
          after_stream: 1,
          promised_stream_id: 2,
          promised_headers: [
            {":method", "GET"},
            {":scheme", "https"},
            {":authority", "localhost:#{0}"},
            {":path", "/pushed-resource"}
          ]
        }
      )

    {:ok, conn} = open_h2_through_connect_mitm("localhost", upstream_port)

    {:ok, conn, ref} =
      Mint.HTTP2.request(conn, "GET", "/push", [{"x-test-marker", "push-refused"}], nil)

    {responses, _conn} = drain(conn, ref, 5_000)

    %{streams: streams, frames: frames, error: error} = Task.await(server_task, 8_000)
    assert error == nil, "Upstream capture error: #{inspect(error)}"

    # Originating request reached upstream as a single stream with our marker.
    [origin] = streams
    assert origin.headers[":path"] == "/push"
    assert origin.headers["x-test-marker"] == "push-refused"
    assert origin.ended?

    # Proxy sent a RST_STREAM(REFUSED_STREAM=0x7) on the PROMISED stream id (2).
    rst_for_promised =
      Enum.find(frames, fn
        {:rst_stream, 2, _code} -> true
        _ -> false
      end)

    assert rst_for_promised, """
    Expected proxy → upstream RST_STREAM for promised stream 2.
    Frames seen: #{inspect(frames)}
    """

    {:rst_stream, 2, code} = rst_for_promised

    assert code == 0x7, """
    RST_STREAM error code must be REFUSED_STREAM (0x7), got 0x#{Integer.to_string(code, 16)}.
    """

    # Original request stream completes 200 with no protocol error visible to client.
    assert Enum.any?(responses, fn
             {:status, ^ref, 200} -> true
             _ -> false
           end),
           "Client should observe 200 OK on the originating stream, got: #{inspect(responses)}"

    refute Enum.any?(responses, fn
             {:error, ^ref, _} -> true
             _ -> false
           end),
           "Client should not see an error on the originating stream: #{inspect(responses)}"
  end

  test "telemetry: refused-push event emitted with promised stream id and error_code" do
    handler_id = "push_promise_refused_test_#{System.unique_integer([:positive])}"

    :ok =
      RemoteTelemetry.attach(
        handler_id,
        [[:alternera_proxy, :streaming, :h2, :push_promise, :refused]]
      )

    try do
      {upstream_port, server_task} =
        H2CaptureUpstream.start(
          n_streams: 1,
          tls: true,
          cn: "localhost",
          idle_timeout: 3_000,
          push_promise: %{
            after_stream: 1,
            promised_stream_id: 4,
            promised_headers: [
              {":method", "GET"},
              {":scheme", "https"},
              {":authority", "localhost"},
              {":path", "/pushed-telemetry"}
            ]
          }
        )

      {:ok, conn} = open_h2_through_connect_mitm("localhost", upstream_port)

      {:ok, conn, ref} = Mint.HTTP2.request(conn, "GET", "/push-telemetry", [], nil)
      _ = drain(conn, ref, 5_000)
      _ = Task.await(server_task, 8_000)

      events = RemoteTelemetry.drain(500)

      [{_event, measurements, metadata}] =
        Enum.filter(events, fn
          {[:alternera_proxy, :streaming, :h2, :push_promise, :refused], _, _} -> true
          _ -> false
        end)

      assert measurements == %{count: 1}
      assert metadata.promised_stream_id == 4
      assert metadata.error_code == 0x7
      assert is_integer(metadata.inbound_stream_id)
      assert metadata.inbound_stream_id > 0
    after
      RemoteTelemetry.detach(handler_id)
    end
  end

  test "follow-up request on same connection succeeds after refused PUSH_PROMISE" do
    {upstream_port, server_task} =
      H2CaptureUpstream.start(
        n_streams: 2,
        tls: true,
        cn: "localhost",
        idle_timeout: 3_000,
        push_promise: %{
          after_stream: 1,
          promised_stream_id: 2,
          promised_headers: [
            {":method", "GET"},
            {":scheme", "https"},
            {":authority", "localhost"},
            {":path", "/pushed"}
          ]
        }
      )

    {:ok, conn} = open_h2_through_connect_mitm("localhost", upstream_port)

    {:ok, conn, ref1} = Mint.HTTP2.request(conn, "GET", "/first", [], nil)
    {:ok, conn, ref2} = Mint.HTTP2.request(conn, "GET", "/second", [], nil)

    {responses, _conn} = drain_refs(conn, [ref1, ref2], 8_000)

    %{streams: streams, frames: frames, error: error} = Task.await(server_task, 10_000)
    assert error == nil, "Upstream capture error: #{inspect(error)}"

    assert length(streams) == 2,
           "Expected both odd streams captured at upstream, got #{length(streams)}: #{inspect(streams)}"

    # The originating stream's PUSH_PROMISE must have been refused.
    assert Enum.any?(frames, fn
             {:rst_stream, 2, 0x7} -> true
             _ -> false
           end),
           "Expected RST_STREAM(REFUSED_STREAM) for promised stream 2: #{inspect(frames)}"

    # Both originating requests get a 200 OK on the client.
    for ref <- [ref1, ref2] do
      assert Enum.any?(responses, fn
               {:status, ^ref, 200} -> true
               _ -> false
             end),
             "Expected 200 OK on ref #{inspect(ref)}, responses: #{inspect(responses)}"
    end
  end

  test "HPACK decoder stays consistent after a refused PUSH_PROMISE (dynamic-table index)" do
    shared = "hpack-consistency-proof"

    {upstream_port, server_task} =
      H2CaptureUpstream.start(
        n_streams: 1,
        tls: true,
        cn: "localhost",
        idle_timeout: 3_000,
        # The response carries a header whose value is also present in the
        # PUSH_PROMISE block. The upstream encodes BOTH with `:store` on one
        # HPAX encoder (push first, then response), so the response emits
        # `x-shared-hpack` as an *indexed reference* to the dynamic-table entry
        # the PUSH_PROMISE created. If the proxy refuses the push WITHOUT
        # decoding its header block, the proxy's upstream HPACK decoder never
        # adds that entry — so this indexed reference resolves to the wrong slot
        # (or out of range → stream/connection error). Decoding the refused
        # block keeps the table in lockstep and the value decodes correctly.
        auto_response: %{
          status: 200,
          headers: [{"x-shared-hpack", shared}],
          body: "",
          end_stream: true
        },
        push_promise: %{
          after_stream: 1,
          promised_stream_id: 2,
          promised_headers: [
            {":method", "GET"},
            {":scheme", "https"},
            {":authority", "localhost"},
            {":path", "/pushed"},
            {"x-shared-hpack", shared}
          ]
        }
      )

    {:ok, conn} = open_h2_through_connect_mitm("localhost", upstream_port)
    {:ok, conn, ref} = Mint.HTTP2.request(conn, "GET", "/hpack-consistency", [], nil)
    {responses, _conn} = drain(conn, ref, 5_000)

    %{error: error} = Task.await(server_task, 8_000)
    assert error == nil, "Upstream capture error: #{inspect(error)}"

    assert Enum.any?(responses, fn
             {:status, ^ref, 200} -> true
             _ -> false
           end),
           "expected 200 on the originating stream, got: #{inspect(responses)}"

    refute Enum.any?(responses, fn
             {:error, ^ref, _} -> true
             _ -> false
           end),
           "client must not see a stream/connection error (HPACK desync): #{inspect(responses)}"

    headers =
      Enum.find_value(responses, [], fn
        {:headers, ^ref, h} -> h
        _ -> nil
      end)

    hmap = Map.new(headers, fn {k, v} -> {String.downcase(k), v} end)

    assert hmap["x-shared-hpack"] == shared,
           "the response header was HPACK-encoded as an index into the entry the refused " <>
             "PUSH_PROMISE created; it must decode correctly (proves the proxy decoded the " <>
             "refused push block). Got: #{inspect(hmap)}"
  end

  # ────────────────────────────────────────────────────────────────────
  # Helpers — CONNECT-MITM tunnel + H2 client + response drain
  # ────────────────────────────────────────────────────────────────────

  defp open_h2_through_connect_mitm(host, port) do
    # Identity-aware (027): source bind in ip mode, proxy-authorization in basic mode.
    {:ok, sock} =
      :gen_tcp.connect(
        String.to_charlist(@proxy_host),
        @proxy_port,
        [:binary, active: false] ++ TestIdentity.bind_opts(:primary),
        5_000
      )

    :ok =
      :gen_tcp.send(
        sock,
        "CONNECT #{host}:#{port} HTTP/1.1\r\nHost: #{host}:#{port}\r\n" <>
          TestIdentity.proxy_auth_line(:primary) <> "\r\n"
      )

    {:ok, _connect_resp} = :gen_tcp.recv(sock, 0, 5_000)

    {:ok, ssl_sock} =
      :ssl.connect(sock,
        [
          {:active, false},
          {:verify, :verify_none},
          {:server_name_indication, String.to_charlist(host)},
          {:alpn_advertised_protocols, ["h2"]}
        ],
        5_000
      )

    case Mint.HTTP2.initiate(:ssl, ssl_sock, host, port, mode: :passive) do
      {:ok, conn} ->
        # Drain initial SETTINGS so Mint applies the proxy's window size.
        conn =
          case Mint.HTTP2.recv(conn, 0, 500) do
            {:ok, c, _} -> c
            _ -> conn
          end

        {:ok, conn}

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp drain(conn, ref, timeout), do: drain_refs(conn, [ref], timeout)

  defp drain_refs(conn, refs, timeout) do
    deadline = System.monotonic_time(:millisecond) + timeout
    do_drain(conn, refs, deadline, [], MapSet.new())
  end

  defp do_drain(conn, refs, deadline, acc, done_set) do
    all_done? = Enum.all?(refs, &MapSet.member?(done_set, &1))

    cond do
      all_done? ->
        {Enum.reverse(acc), conn}

      System.monotonic_time(:millisecond) >= deadline ->
        {Enum.reverse(acc), conn}

      true ->
        remaining = max(deadline - System.monotonic_time(:millisecond), 0)

        case Mint.HTTP2.recv(conn, 0, remaining) do
          {:ok, conn, responses} ->
            new_done =
              Enum.reduce(responses, done_set, fn
                {:done, r}, set -> MapSet.put(set, r)
                _, set -> set
              end)

            do_drain(conn, refs, deadline, Enum.reverse(responses) ++ acc, new_done)

          {:error, conn, _reason, responses} ->
            {Enum.reverse(responses ++ acc), conn}
        end
    end
  end
end

ExUnit.run()
