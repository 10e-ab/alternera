Code.require_file("system_test/support/system_test_bootstrap.ex")
Code.require_file("system_test/support/byte_faithful_helper.ex")
ReactiveProxy.SystemTest.Bootstrap.start()

ExUnit.start(autorun: false)

defmodule ReactiveProxy.SystemTest.StreamingH2AlpnFidelityTest do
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

  alias ReactiveProxy.SystemTest.ByteFaithfulHelper, as: BF
  alias ReactiveProxy.SystemTest.SystemTestHelper

  @proxy_port String.to_integer(System.get_env("PROXY_PORT", "8888"))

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
      SystemTestHelper.update_tenant_outbound_protocol(tenant, :auto)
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

    captured = Task.await(server_task, 15_000)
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

    [stream] = Task.await(server_task, 10_000)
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
      "keyId=\"test-key\",algorithm=\"hmac-sha256\",signature=\"" <>
        Base.encode64(:crypto.strong_rand_bytes(32)) <>
        "\""

    exotic_b64 = Base.encode64(:crypto.strong_rand_bytes(40))
    exotic_with_ws = "  leading and  trailing  "

    headers = [
      {"signature", exotic_signature},
      {"x-base64", exotic_b64},
      {"x-spaces", exotic_with_ws}
    ]

    {:ok, conn, ref} = Mint.HTTP2.request(conn, "GET", "/exotic", headers, nil)
    _ = drain_responses(conn, 1, 5_000, [ref])

    [stream] = Task.await(server_task, 10_000)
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

    captured = Task.await(server_task, 30_000)

    by_index =
      Enum.into(captured, %{}, fn %{headers: h, data: d} -> {h["x-stream-index"], d} end)

    Enum.each(Enum.with_index(payloads), fn {expected, i} ->
      actual = Map.get(by_index, to_string(i))

      assert actual == expected,
             "DATA byte mismatch on stream #{i}: " <>
               "expected_size=#{byte_size(expected)} got_size=#{if is_binary(actual), do: byte_size(actual), else: :nil}"
    end)
  end

  # ------------------------------------------------------------------
  # Helpers — minimal H2 capture upstream + CONNECT-MITM H2 client
  # ------------------------------------------------------------------

  # Open a CONNECT-MITM tunnel through the proxy and complete an inner
  # TLS handshake with ALPN h2. Then hand the TLS socket to
  # `Mint.HTTP2.initiate/4` to drive H2 over the tunnel.
  defp open_h2_through_connect_mitm(host, port) do
    {:ok, sock} =
      :gen_tcp.connect(
        ~c"127.0.0.1",
        @proxy_port,
        [:binary, active: false, ip: {127, 0, 0, 3}],
        5_000
      )

    :ok =
      :gen_tcp.send(sock, "CONNECT #{host}:#{port} HTTP/1.1\r\nHost: #{host}:#{port}\r\n\r\n")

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

    # Mint.HTTP2.initiate/4 takes a transport socket and runs the H2
    # connection preface + initial SETTINGS exchange.
    case Mint.HTTP2.initiate(:ssl, ssl_sock, host, port, mode: :passive) do
      {:ok, conn} -> {:ok, conn}
      {:error, reason} -> {:error, reason}
    end
  end

  defp drain_responses(conn, expected_count, timeout, refs \\ []) do
    deadline = System.monotonic_time(:millisecond) + timeout
    do_drain(conn, expected_count, deadline, refs, MapSet.new())
  end

  defp do_drain(conn, expected, deadline, refs, done_set) do
    cond do
      MapSet.size(done_set) >= expected ->
        {:ok, conn}

      true ->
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

  defp start_h2_capture_upstream(n_streams, opts \\ []) do
    capture_order = Keyword.get(opts, :capture_order, true)

    {cert_der, key_entry} = self_signed_cert("localhost")

    {:ok, listen} =
      :ssl.listen(0, [
        :binary,
        {:active, false},
        {:reuseaddr, true},
        {:ip, {127, 0, 0, 1}},
        {:cert, cert_der},
        {:key, key_entry},
        {:alpn_preferred_protocols, ["h2"]}
      ])

    {:ok, {_ip, port}} = :ssl.sockname(listen)

    parent = self()
    ref = make_ref()

    task =
      Task.async(fn ->
        send(parent, {ref, :listening})

        with {:ok, raw} <- :ssl.transport_accept(listen, 10_000),
             {:ok, sock} <- :ssl.handshake(raw, [], 5_000) do
          # TODO(T016): drive a real H2 frame parser here. For now we
          # leave a placeholder that returns enough metadata for the
          # asserts to attempt comparison and FAIL clearly.
          result =
            try do
              capture_h2_streams(sock, n_streams, capture_order)
            rescue
              e -> {:error, {:capture_failed, e}}
            after
              :ssl.close(sock)
              :ssl.close(listen)
            end

          result
        else
          err ->
            :ssl.close(listen)
            err
        end
      end)

    receive do
      {^ref, :listening} -> :ok
    after
      1_000 -> :ok
    end

    {port, task}
  end

  # Minimal H2 frame loop — returns a list of
  # `%{headers: %{name => val}, header_order: [name, ...], data: binary}`,
  # one per inbound HEADERS-terminating stream up to `n` streams.
  #
  # NOTE: This is intentionally minimal. It uses HPAX (already a dep of
  # this project via Mint) for header decode. It accepts the 24-byte
  # connection preface, sends an empty SETTINGS, and reads frames until
  # `n` streams have been seen with END_STREAM.
  defp capture_h2_streams(sock, n, capture_order) do
    # 24-byte preface
    {:ok, preface} = :ssl.recv(sock, 24, 5_000)

    unless preface == "PRI * HTTP/2.0\r\n\r\nSM\r\n\r\n" do
      raise "bad preface: #{inspect(preface)}"
    end

    # Send empty SETTINGS frame: <len:24=0><type=4><flags=0><R:1><sid:31=0>
    :ok = :ssl.send(sock, <<0::24, 4, 0, 0::32>>)

    # NOTE: For the purpose of this failing TDD test, we don't fully
    # implement an H2 server. We read frames until we have `n` streams
    # with END_STREAM and decode HEADERS via HPAX. If anything goes
    # wrong (likely until the streaming proxy is implemented), the
    # tests above will fail with a clear capture failure — which is
    # the expected RED state.
    decoder = HPAX.new(4096)
    do_capture(sock, n, capture_order, %{}, decoder, <<>>)
  end

  defp do_capture(_sock, 0, _co, acc, _dec, _buf), do: Map.values(acc)

  defp do_capture(sock, n, capture_order, acc, decoder, buf) do
    case ensure_frame(sock, buf, 5_000) do
      {:ok, frame, rest} ->
        case parse_frame(frame) do
          {:headers, sid, end_stream?, header_block, _rest} ->
            {:ok, decoded, decoder1} = HPAX.decode(header_block, decoder)
            order = Enum.map(decoded, fn {k, _} -> k end)
            map = Enum.into(decoded, %{})

            stream =
              Map.update(
                acc,
                sid,
                %{headers: map, header_order: if(capture_order, do: order, else: []), data: <<>>},
                fn s -> %{s | headers: Map.merge(s.headers, map)} end
              )

            if end_stream? do
              # Send END_STREAM 200 on this stream.
              {resp_block, _enc} = HPAX.encode(:store, [{":status", "200"}], HPAX.new(4096))
              hdr_frame_len = byte_size(resp_block)

              hdr_frame =
                <<hdr_frame_len::24, 1, 0x05, 0::1, sid::31, resp_block::binary>>

              :ssl.send(sock, hdr_frame)

              if map_size(stream) >= n do
                Map.values(stream)
              else
                do_capture(sock, n, capture_order, stream, decoder1, rest)
              end
            else
              do_capture(sock, n, capture_order, stream, decoder1, rest)
            end

          {:data, sid, end_stream?, payload, _rest} ->
            updated =
              Map.update(
                acc,
                sid,
                %{headers: %{}, header_order: [], data: payload},
                fn s -> %{s | data: s.data <> payload} end
              )

            if end_stream? do
              if map_size(updated) >= n do
                Map.values(updated)
              else
                do_capture(sock, n, capture_order, updated, decoder, rest)
              end
            else
              do_capture(sock, n, capture_order, updated, decoder, rest)
            end

          :ignore ->
            do_capture(sock, n, capture_order, acc, decoder, rest)
        end

      {:error, reason} ->
        {:error, {:read_failed, reason, Map.values(acc)}}
    end
  end

  defp ensure_frame(sock, buf, timeout) when byte_size(buf) >= 9 do
    <<len::24, _type, _flags, _r::1, _sid::31, _rest::binary>> = buf

    needed = 9 + len

    if byte_size(buf) >= needed do
      <<frame::binary-size(needed), tail::binary>> = buf
      {:ok, frame, tail}
    else
      case :ssl.recv(sock, needed - byte_size(buf), timeout) do
        {:ok, more} -> ensure_frame(sock, buf <> more, timeout)
        err -> err
      end
    end
  end

  defp ensure_frame(sock, buf, timeout) do
    case :ssl.recv(sock, 0, timeout) do
      {:ok, data} -> ensure_frame(sock, buf <> data, timeout)
      err -> err
    end
  end

  defp parse_frame(<<len::24, type, flags, _r::1, sid::31, payload::binary-size(len)>>) do
    end_stream? = Bitwise.band(flags, 0x1) == 0x1

    case type do
      # HEADERS
      0x1 ->
        # Strip optional padding / priority — keep simple: assume neither.
        {:headers, sid, end_stream?, payload, <<>>}

      # DATA
      0x0 ->
        {:data, sid, end_stream?, payload, <<>>}

      _ ->
        :ignore
    end
  end

  defp self_signed_cert(cn) do
    key = X509.PrivateKey.new_ec(:secp256r1)
    cert = X509.Certificate.self_signed(key, "/CN=#{cn}", validity: 365)
    {X509.Certificate.to_der(cert), {:ECPrivateKey, X509.PrivateKey.to_der(key)}}
  end
end

ExUnit.run()
