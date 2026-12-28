Code.require_file("system_test/support/system_test_bootstrap.ex")
Code.require_file("system_test/support/streaming_raw_upstream_helper.ex")
Code.require_file("system_test/support/h2_capture_upstream.ex")
Alternera.SystemTest.Bootstrap.start()

ExUnit.start(autorun: false)

defmodule Alternera.SystemTest.StreamingH2AlpnFidelityTest do
  @moduledoc """
  Spec § 023-streaming-proxy Acceptance Scenario 3 (T016).

  Inbound HTTP/2 over TLS via ALPN `h2` inside a CONNECT-MITM tunnel.
  The client opens an HTTP/2 connection through the proxy, multiplexes
  several streams to a synthetic h2 upstream, and asserts:

    - the upstream receives identical `:method`, `:path`, `:scheme`,
      `:authority` for each stream
    - the upstream receives the same set and **order** of header
      fields per stream
    - header values are byte-identical (including exotic encodings:
      whitespace, signatures, base64)
    - DATA payloads are byte-identical across streams

  The synthetic upstream is built from `:ssl` + a hand-rolled minimal
  HTTP/2 server that records the inbound `:headers` blocks (preserving
  order via `Mint.HTTP2`'s decoded header list). For decoding we
  delegate to Mint's HPACK implementation in-process (the proxy already
  uses HPAX/Mint, so re-using it on the test upstream is consistent
  with what the proxy's outbound encoder produces).

  EXPECTED STATE: RED until T032-T036 (H2 sub-modules re-anchored), T041
  (H2Codec), T043 (Forwarder), T044 (dispatch wiring). The legacy
  parse-and-reserialize path goes through Mint's encoder which already
  preserves order in practice but the recording side has not yet been
  tagged `forwarding_mode: :streaming`, so the schema assertion would
  fail.

  TODO(T016): the synthetic h2 upstream below is a sketch. Once
  `system_test/support/protocol_test_server.ex` gains an "h2 capture"
  mode that exposes received header lists in order plus DATA bytes per
  stream, this file should switch to that helper. For now we use
  `Mint.HTTP2`-on-`:ssl.listen` as a poor man's recorder.
  """
  use ExUnit.Case, async: false
  @moduletag :system_test
  @moduletag :streaming

  alias Alternera.SystemTest.H2CaptureUpstream
  alias Alternera.SystemTest.SystemTestHelper
  alias Alternera.SystemTest.TestIdentity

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

  test "5 multiplexed H2 streams: pseudo-headers preserved at upstream" do
    {upstream_port, server_task} = start_h2_capture_upstream(5)

    # Open H2 over the CONNECT-MITM tunnel using Mint.HTTP2 directly. We
    # connect to the proxy on 8888, issue CONNECT, then upgrade to TLS with
    # ALPN h2 and use Mint to drive the H2 conversation.
    {:ok, conn} = open_h2_through_connect_mitm("localhost", upstream_port)

    requests =
      for i <- 1..5 do
        path = "/stream-#{i}"
        body = "body-bytes-#{i}-#{:crypto.strong_rand_bytes(16) |> Base.encode16()}"

        headers = [
          {"x-stream-index", to_string(i)},
          {"x-test-marker", "marker-#{i}"},
          {"content-type", "application/octet-stream"},
          {"content-length", to_string(byte_size(body))}
        ]

        {path, body, headers}
      end

    {refs, conn} =
      Enum.reduce(requests, {[], conn}, fn {path, body, headers}, {acc, c} ->
        {:ok, c, ref} = Mint.HTTP2.request(c, "POST", path, headers, body)
        {[{ref, path, body, headers} | acc], c}
      end)

    # Drain responses (best effort — we mostly care about upstream capture).
    _ = drain_responses(conn, length(refs), 5_000)

    %{streams: captured, error: error} = Task.await(server_task, 15_000)
    assert error == nil, "Upstream capture error: #{inspect(error)}"
    assert is_list(captured), "Upstream did not capture streams: #{inspect(captured)}"
    assert length(captured) == 5, "Expected 5 streams, got #{length(captured)}"

    Enum.each(captured, fn %{headers: hdrs, data: data} = stream ->
      assert hdrs[":method"] == "POST",
             "method pseudo-header lost: #{inspect(stream)}"

      # Mint, when handed a `:ssl` transport via `Mint.HTTP2.initiate/5`,
      # emits `:scheme = "ssl"` rather than `"https"` (Mint derives the
      # scheme from the transport atom and there's no override). The
      # proxy forwards the value byte-faithfully, so the upstream sees
      # whatever the client sent. For this fidelity test we accept
      # "ssl" alongside the expected schemes — the assertion is that
      # the pseudo-header survives, not that we rewrote it.
      assert hdrs[":scheme"] in ["https", "http", "ssl"],
             "scheme pseudo-header lost: #{inspect(hdrs)}"

      assert is_binary(hdrs[":path"]) and String.starts_with?(hdrs[":path"], "/stream-"),
             "path pseudo-header lost: #{inspect(hdrs)}"

      assert is_binary(hdrs[":authority"]) and hdrs[":authority"] != "",
             "authority pseudo-header lost: #{inspect(hdrs)}"

      idx = hdrs["x-stream-index"]
      assert is_binary(idx), "x-stream-index missing: #{inspect(hdrs)}"
      assert hdrs["x-test-marker"] == "marker-#{idx}", "marker mismatch: #{inspect(hdrs)}"

      expected_body = "body-bytes-#{idx}-"
      assert String.starts_with?(data, expected_body), "DATA byte mismatch: #{inspect(data)}"
    end)
  end

  test "header field order preserved across HPACK encode" do
    {upstream_port, server_task} = start_h2_capture_upstream(1, capture_order: true)
    {:ok, conn} = open_h2_through_connect_mitm("localhost", upstream_port)

    # An ordered set of regular headers — the order MUST be preserved
    # across the proxy's HPACK encode (FR-001).
    ordered_headers = [
      {"x-first", "1"},
      {"x-second", "2"},
      {"x-third", "3"},
      {"x-fourth", "4"},
      {"x-fifth", "5"}
    ]

    {:ok, conn, ref} = Mint.HTTP2.request(conn, "GET", "/order", ordered_headers, nil)
    _ = drain_responses(conn, 1, 5_000, [ref])

    %{streams: [stream], error: error} = Task.await(server_task, 10_000)
    assert error == nil, "Upstream capture error: #{inspect(error)}"
    upstream_order = stream.header_order

    expected_order = Enum.map(ordered_headers, fn {k, _} -> k end)

    # The pseudo-headers come first in HPACK output; the regular headers
    # should appear in their original relative order afterward.
    upstream_regular_order =
      upstream_order
      |> Enum.reject(&String.starts_with?(&1, ":"))
      |> Enum.filter(&(&1 in expected_order))

    assert upstream_regular_order == expected_order,
           """
           Header order violated by streaming HPACK encode.

           Sent:     #{inspect(expected_order)}
           Upstream: #{inspect(upstream_regular_order)}
           Full:     #{inspect(upstream_order)}
           """
  end

  test "header values byte-identical for exotic encodings" do
    {upstream_port, server_task} = start_h2_capture_upstream(1)
    {:ok, conn} = open_h2_through_connect_mitm("localhost", upstream_port)

    exotic_signature =
      ~s(keyId="test-key",algorithm="hmac-sha256",signature=") <>
        Base.encode64(:crypto.strong_rand_bytes(32)) <>
        "\""

    exotic_b64 = Base.encode64(:crypto.strong_rand_bytes(40))
    # Interior runs of SP and an HTAB are valid and must arrive untouched.
    # Leading or trailing whitespace makes the request malformed in HTTP/2
    # (RFC 9113 §8.2.1); the next test pins that it is refused.
    exotic_with_ws = "interior  double   spaces\tand a tab"

    headers = [
      {"signature", exotic_signature},
      {"x-base64", exotic_b64},
      {"x-spaces", exotic_with_ws}
    ]

    {:ok, conn, ref} = Mint.HTTP2.request(conn, "GET", "/exotic", headers, nil)
    _ = drain_responses(conn, 1, 5_000, [ref])

    %{streams: [stream], error: error} = Task.await(server_task, 10_000)
    assert error == nil, "Upstream capture error: #{inspect(error)}"
    hdrs = stream.headers

    assert hdrs["signature"] == exotic_signature,
           """
           Signature header value mutated.
           sent:     #{inspect(exotic_signature)}
           upstream: #{inspect(hdrs["signature"])}
           """

    assert hdrs["x-base64"] == exotic_b64,
           "base64 header value mutated: #{inspect(hdrs["x-base64"])}"

    assert hdrs["x-spaces"] == exotic_with_ws,
           "whitespace-bearing header trimmed: #{inspect(hdrs["x-spaces"])}"
  end

  # A value with leading or trailing whitespace is malformed in HTTP/2 (RFC
  # 9113 §8.2.1); an HTTP/1.1 origin would trim it while a rule matched it
  # as written. The proxy resets the stream on arrival and never dials. Mint
  # refuses to send such a value, so the HEADERS frame is written by hand on
  # its connection.
  test "a header value with leading or trailing whitespace is refused" do
    {upstream_port, server_task} = start_h2_capture_upstream(1, accept_timeout: 3_000)
    {:ok, conn} = open_h2_through_connect_mitm("localhost", upstream_port)

    stream_id = conn.next_stream_id

    send_raw_get(conn, stream_id, [
      {":method", "GET"},
      {":scheme", "https"},
      {":authority", "localhost:#{upstream_port}"},
      {":path", "/padded"},
      {"x-spaces", "  padded  "}
    ])

    # PROTOCOL_ERROR (RFC 9113 §7).
    assert await_raw_reset(conn, stream_id, 5_000) == {:reset, 0x1}

    assert %{streams: [], error: {:accept_failed, {:error, :timeout}}} =
             Task.await(server_task, 10_000),
           "the upstream was dialed for a malformed request"
  end

  test "DATA byte-equality across multiple streams of varying sizes" do
    {upstream_port, server_task} = start_h2_capture_upstream(3)
    {:ok, conn} = open_h2_through_connect_mitm("localhost", upstream_port)

    payloads = [
      :crypto.strong_rand_bytes(1024),
      :crypto.strong_rand_bytes(64 * 1024),
      :crypto.strong_rand_bytes(256 * 1024)
    ]

    {refs, conn} =
      payloads
      |> Enum.with_index()
      |> Enum.reduce({[], conn}, fn {body, i}, {acc, c} ->
        headers = [
          {"x-stream-index", to_string(i)},
          {"content-length", to_string(byte_size(body))}
        ]

        {:ok, c, ref} = Mint.HTTP2.request(c, "POST", "/data-#{i}", headers, body)
        {[ref | acc], c}
      end)

    _ = drain_responses(conn, length(refs), 15_000, refs)

    %{streams: captured, error: error} = Task.await(server_task, 30_000)
    assert error == nil, "Upstream capture error: #{inspect(error)}"

    by_index =
      Enum.into(captured, %{}, fn %{headers: h, data: d} -> {h["x-stream-index"], d} end)

    Enum.each(Enum.with_index(payloads), fn {expected, i} ->
      actual = Map.get(by_index, to_string(i))

      assert actual == expected,
             "DATA byte mismatch on stream #{i}: " <>
               "expected_size=#{byte_size(expected)} got_size=#{if is_binary(actual), do: byte_size(actual), else: nil}"
    end)
  end

  # ------------------------------------------------------------------
  # Helpers — minimal H2 capture upstream + CONNECT-MITM H2 client
  # ------------------------------------------------------------------

  # Open a CONNECT-MITM tunnel through the proxy and complete an inner
  # TLS handshake with ALPN h2. Then hand the TLS socket to
  # `Mint.HTTP2.initiate/4` to drive H2 over the tunnel.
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
      :ssl.connect(
        sock,
        [
          {:active, false},
          {:verify, :verify_none},
          {:server_name_indication, String.to_charlist(host)},
          {:alpn_advertised_protocols, ["h2"]}
        ],
        5_000
      )

    # Mint.HTTP2.initiate/4 takes a transport socket and runs the H2
    # connection preface + initial SETTINGS exchange.
    case Mint.HTTP2.initiate(:ssl, ssl_sock, host, port, mode: :passive) do
      {:ok, conn} ->
        # Drain the server's initial SETTINGS so Mint applies its
        # `initial_window_size` (the proxy advertises ~4 MiB) before
        # we send any DATA frames — otherwise Mint sticks with the
        # RFC default 65 535 and large request bodies fail with
        # `{:exceeds_window_size, :request, 65535}`.
        conn = drain_settings(conn, 500)
        {:ok, conn}

      {:error, reason} ->
        {:error, reason}
    end
  end

  # Best-effort: pump `Mint.HTTP2.recv/3` until any responses arrive
  # (typically only the server SETTINGS+ACK) or the timeout fires. We
  # only need this once at handshake time so Mint reads the SETTINGS
  # frame and applies its `initial_window_size`.
  defp drain_settings(conn, timeout) do
    case Mint.HTTP2.recv(conn, 0, timeout) do
      {:ok, conn, _responses} -> conn
      {:error, conn, _reason, _responses} -> conn
    end
  end

  defp drain_responses(conn, expected_count, timeout, refs \\ []) do
    deadline = System.monotonic_time(:millisecond) + timeout
    do_drain(conn, expected_count, deadline, refs, MapSet.new())
  end

  defp do_drain(conn, expected, deadline, refs, done_set) do
    if MapSet.size(done_set) >= expected do
      {:ok, conn}
    else
      remaining = max(deadline - System.monotonic_time(:millisecond), 0)

      if remaining <= 0 do
        {:timeout, conn}
      else
        case Mint.HTTP2.recv(conn, 0, remaining) do
          {:ok, conn, responses} ->
            new_done =
              Enum.reduce(responses, done_set, fn
                {:done, ref}, acc -> MapSet.put(acc, ref)
                _, acc -> acc
              end)

            do_drain(conn, expected, deadline, refs, new_done)

          {:error, _conn, _reason, _responses} ->
            {:error, conn}
        end
      end
    end
  end

  # A request without a body as one HEADERS frame (END_STREAM, END_HEADERS).
  # `:no_store` leaves the HPACK tables of both ends as they were.
  defp send_raw_get(conn, stream_id, headers) do
    {block, _table} =
      HPAX.encode(for({name, value} <- headers, do: {:no_store, name, value}), HPAX.new(4096))

    block = IO.iodata_to_binary(block)

    :ok =
      :ssl.send(conn.socket, [
        <<byte_size(block)::24, 0x1::8, 0x5::8, 0::1, stream_id::31>>,
        block
      ])
  end

  # Reads frames until one ends `stream_id`: `{:reset, error_code}` for an
  # RST_STREAM, `{:answered, frame_type}` for a HEADERS or DATA frame, or
  # `{:connection_error, reason}`. What Mint has read but not handled
  # (`conn.buffer`) comes first.
  defp await_raw_reset(conn, stream_id, timeout),
    do: do_await_raw_reset(conn.socket, stream_id, conn.buffer, timeout)

  defp do_await_raw_reset(
         socket,
         stream_id,
         <<size::24, type::8, _flags::8, _::1, id::31, payload::binary-size(size), rest::binary>>,
         timeout
       ) do
    case {type, id} do
      {0x3, ^stream_id} ->
        <<code::32>> = payload
        {:reset, code}

      {type, ^stream_id} when type in [0x0, 0x1] ->
        {:answered, type}

      _other ->
        do_await_raw_reset(socket, stream_id, rest, timeout)
    end
  end

  defp do_await_raw_reset(socket, stream_id, buffer, timeout) do
    case :ssl.recv(socket, 0, timeout) do
      {:ok, bytes} -> do_await_raw_reset(socket, stream_id, buffer <> bytes, timeout)
      {:error, reason} -> {:connection_error, reason}
    end
  end

  defp start_h2_capture_upstream(n_streams, opts \\ []) do
    H2CaptureUpstream.start(
      Keyword.merge(
        [n_streams: n_streams, tls: true, cn: "localhost", idle_timeout: 10_000],
        opts
      )
    )
  end
end

ExUnit.run()
