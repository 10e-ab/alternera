Code.require_file("system_test/support/system_test_bootstrap.ex")
Code.require_file("system_test/support/streaming_raw_upstream_helper.ex")
Code.require_file("system_test/support/remote_telemetry.ex")
AlterneraProxy.SystemTest.Bootstrap.start()

ExUnit.start(autorun: false)

defmodule AlterneraProxy.SystemTest.StreamingH2BodyMatcherUnderCapTest do
  @moduledoc """
  Phase B (H2) — body matcher dispatch on the streaming HTTP/2 codec.

  Mirrors `streaming_body_matcher_under_cap_test.exs` (HTTP/1.1 H1Codec)
  for the H2 path. Exercises the deferred-HEADERS / body-pre-buffer
  dispatch added in `H2Codec.dispatch_after_inbound_headers/5` and
  `dispatch_phase_b_end_stream/2`.

  Uses raw h2c reverse-proxy semantics (relative `:path`, `:authority`
  set to the upstream host:port) so the request flows through the
  streaming H2 codec rather than the legacy `Http2Handler` —
  `Http2Handler.attempt_byte_faithful` deliberately falls back to legacy
  when `:path` is an absolute URI (forward-proxy h2c), which is what
  Mint.HTTP2 emits when given a full URL string. This test sidesteps
  that by hand-rolling the H2 client.
  """
  use ExUnit.Case, async: false
  require Logger
  import Bitwise

  @moduletag :system_test
  @moduletag :streaming

  alias AlterneraProxy.SystemTest.RemoteTelemetry
  alias AlterneraProxy.SystemTest.StreamingRawUpstreamHelper, as: BF
  alias AlterneraProxy.SystemTest.SystemTestHelper

  @phoenix_base_url "http://localhost:#{System.get_env("PHOENIX_PORT", "4000")}/api"
  @tenant_id BF.system_test_tenant_id()
  @h2_preface "PRI * HTTP/2.0\r\n\r\nSM\r\n\r\n"

  setup_all do
    {proxy_running, phoenix_running} = SystemTestHelper.verify_services_running()
    unless proxy_running, do: raise("Proxy server must be running on port 8888")
    unless phoenix_running, do: raise("Phoenix server must be running on port 4000")

    api_key = SystemTestHelper.get_system_test_api_key()
    cleanup_all_tests(@tenant_id, api_key)

    tenant = SystemTestHelper.get_system_test_tenant()
    {:ok, _} = SystemTestHelper.update_tenant_inbound_protocol(tenant, :http2)
    {:ok, _} = SystemTestHelper.update_tenant_outbound_protocol(tenant, :http2)

    # A body condition is evaluated only while the tenant allows body
    # matching, which is off by default. The bodies here are about 50 KB.
    {:ok, _} =
      SystemTestHelper.update_tenant_via_api(@tenant_id, %{
        body_matching_enabled: true,
        body_match_max_bytes: 65_536
      })

    on_exit(fn ->
      cleanup_all_tests(@tenant_id, api_key)
      # The tenant is shared with every other system test file.
      SystemTestHelper.update_tenant_via_api(@tenant_id, %{body_matching_enabled: false})
      tenant = SystemTestHelper.get_system_test_tenant()
      SystemTestHelper.update_tenant_inbound_protocol(tenant, :http1)
      SystemTestHelper.update_tenant_outbound_protocol(tenant, :auto)
    end)

    {:ok, api_key: api_key}
  end

  setup do
    handler_id = "streaming-h2-body-buffered-#{:erlang.unique_integer([:positive])}"

    RemoteTelemetry.attach(
      handler_id,
      [[:alternera_proxy, :streaming, :body_inspection, :buffered]]
    )

    on_exit(fn -> RemoteTelemetry.detach(handler_id) end)

    {:ok, handler_id: handler_id}
  end

  test "h2c POST whose body matches mock → mock fires; upstream sentinel never accepts", %{
    api_key: api_key
  } do
    mock_path = "/api/orders-h2-#{System.unique_integer([:positive])}"

    {:ok, mock} =
      create_mock(
        @tenant_id,
        %{
          name: "H2 body matcher mock #{mock_path}",
          conditions: %{
            "url" => %{"type" => "url", "operator" => "contains", "pattern" => mock_path},
            "request_body_json" => %{
              "type" => "request_body_json",
              "operator" => "json_path",
              "json_path" => "$.user.id",
              "expected_value" => "42"
            }
          },
          status_code: 200,
          response_text_body: ~s({"mock":"fired_h2"}),
          response_headers: %{"content-type" => "application/json"}
        },
        api_key
      )

    on_exit(fn -> delete_test(@tenant_id, mock.id, api_key) end)
    Process.sleep(500)

    padding = String.duplicate("x", 50_000)
    json_body = ~s({"user":{"id":42,"name":"alice"},"padding":"#{padding}"})

    assert byte_size(json_body) >= 50_000 and byte_size(json_body) < 1_048_576

    # Sentinel upstream: accepts the proxy's TCP connection (the streaming
    # H2 dispatcher opens the upstream socket eagerly to fail fast on
    # connect errors), then captures any bytes the proxy sends. Phase B's
    # short-circuit means the proxy must NOT send any HTTP/2 HEADERS or
    # DATA frames toward upstream — the connection-preface bytes don't
    # count (those are sent before any stream is opened).
    {:ok, sentinel_listen} =
      :gen_tcp.listen(0, [:binary, active: false, reuseaddr: true, ip: {127, 0, 0, 1}])

    {:ok, sentinel_port} = :inet.port(sentinel_listen)

    sentinel_task =
      Task.async(fn ->
        case :gen_tcp.accept(sentinel_listen, 3_000) do
          {:ok, sock} ->
            bytes = recv_all(sock, 1_500, <<>>)
            :gen_tcp.close(sock)
            :gen_tcp.close(sentinel_listen)
            {:connected, bytes}

          {:error, :timeout} ->
            :gen_tcp.close(sentinel_listen)
            :no_connection
        end
      end)

    {:ok, sock} = BF.connect_proxy()

    response =
      h2c_post(
        sock,
        authority: "127.0.0.1:#{sentinel_port}",
        path: mock_path,
        body: json_body
      )

    :gen_tcp.close(sock)

    assert response.status == 200,
           "Expected mock 200; got status=#{inspect(response.status)} body=#{inspect(response.body)}"

    assert response.body =~ "fired_h2",
           "Expected mock body; got: #{inspect(response.body)}"

    sentinel_result = Task.await(sentinel_task, 5_000)

    case sentinel_result do
      :no_connection ->
        :ok

      {:connected, bytes} ->
        # Proxy opened the upstream TCP connection (eager connect) and
        # sent its preface + initial SETTINGS frame, but Phase B should
        # have short-circuited BEFORE forwarding any HEADERS or DATA.
        # Strip the preface + accept any number of SETTINGS frames; what
        # remains must be empty.
        leftover = drop_preface_and_settings(bytes)

        assert leftover == <<>>,
               """
               Phase B did not short-circuit on body match — upstream observed
               #{byte_size(leftover)} bytes of post-preface/post-SETTINGS traffic
               (HEADERS/DATA expected to NOT be forwarded). Bytes: #{inspect(leftover, limit: 80)}
               """
    end

    Process.sleep(200)
    events = RemoteTelemetry.drain()

    assert events != [],
           """
           Expected `[:alternera_proxy, :streaming, :body_inspection,
           :buffered]` to fire once for the under-cap H2 body. Got: #{inspect(events)}
           """
  end

  test "h2c POST whose body does NOT match mock → body bytes reach upstream intact", %{
    api_key: api_key
  } do
    mock_path = "/api/orders-h2-no-match-#{System.unique_integer([:positive])}"

    {:ok, mock} =
      create_mock(
        @tenant_id,
        %{
          name: "H2 body matcher mock that won't match #{mock_path}",
          conditions: %{
            "url" => %{"type" => "url", "operator" => "contains", "pattern" => mock_path},
            "request_body_json" => %{
              "type" => "request_body_json",
              "operator" => "json_path",
              "json_path" => "$.user.id",
              "expected_value" => "999"
            }
          },
          status_code: 200,
          response_text_body: ~s({"mock":"should_not_fire_h2"})
        },
        api_key
      )

    on_exit(fn -> delete_test(@tenant_id, mock.id, api_key) end)
    Process.sleep(500)

    padding = String.duplicate("y", 49_000)
    json_body = ~s({"user":{"id":42,"name":"alice"},"padding":"#{padding}"})

    {upstream_port, server_task} = start_h2c_capture_upstream(1)

    {:ok, sock} = BF.connect_proxy()

    response =
      h2c_post(
        sock,
        authority: "127.0.0.1:#{upstream_port}",
        path: mock_path,
        body: json_body
      )

    :gen_tcp.close(sock)

    refute response.body =~ "should_not_fire_h2",
           "Mock fired on non-matching body: #{inspect(response.body)}"

    captured = Task.await(server_task, 15_000)

    assert is_list(captured) and captured != [],
           "Upstream did not see any streams: #{inspect(captured)}"

    [first | _] = captured

    assert first.data == json_body,
           """
           DATA bytes did not reach upstream intact when Phase B body matcher
           did not match — sent #{byte_size(json_body)} bytes; upstream got
           #{byte_size(first.data)} bytes.
           """
  end

  # ------------------------------------------------------------------
  # h2c reverse-proxy client (raw H2 frames over plain TCP)
  # ------------------------------------------------------------------

  # Sends preface + SETTINGS, opens stream 1 with HEADERS+DATA, drains
  # the response (server SETTINGS, ACKs, HEADERS, DATA), and returns
  # `%{status: int, headers: map, body: binary}`. Note: `:authority`
  # MUST be the upstream host:port (NOT the proxy), so the proxy
  # interprets the request in reverse-proxy mode.
  defp h2c_post(sock, opts) do
    authority = Keyword.fetch!(opts, :authority)
    path = Keyword.fetch!(opts, :path)
    body = Keyword.fetch!(opts, :body)

    :ok = :gen_tcp.send(sock, @h2_preface)
    :ok = :gen_tcp.send(sock, frame(0x4, 0, 0, <<>>))

    pseudo_headers = [
      {:store, ":method", "POST"},
      {:store, ":scheme", "http"},
      {:store, ":authority", authority},
      {:store, ":path", path},
      {:store, "content-type", "application/json"},
      {:store, "content-length", to_string(byte_size(body))}
    ]

    {hbf, _enc} = HPAX.encode(pseudo_headers, HPAX.new(4096))
    hbf_bin = IO.iodata_to_binary(hbf)

    # HEADERS with END_HEADERS (0x4)
    :ok = :gen_tcp.send(sock, frame(0x1, 0x4, 1, hbf_bin))
    # DATA frames respecting the default max_frame_size of 16,384 bytes.
    # END_STREAM is set on the last fragment.
    :ok = send_data_frames(sock, 1, body, 16_384)

    drain_response(sock, 5_000)
  end

  defp recv_all(sock, timeout_ms, acc) do
    case :gen_tcp.recv(sock, 0, timeout_ms) do
      {:ok, data} -> recv_all(sock, timeout_ms, acc <> data)
      {:error, _} -> acc
    end
  end

  defp drop_preface_and_settings(bytes) do
    case bytes do
      <<@h2_preface, rest::binary>> -> drop_settings_frames(rest)
      _ -> bytes
    end
  end

  defp drop_settings_frames(<<len::24, 0x4::8, _flags::8, _r::1, _sid::31, _payload::binary-size(len), rest::binary>>) do
    drop_settings_frames(rest)
  end

  defp drop_settings_frames(rest), do: rest

  defp send_data_frames(sock, sid, body, max_frame_size) when byte_size(body) <= max_frame_size do
    :gen_tcp.send(sock, frame(0x0, 0x1, sid, body))
  end

  defp send_data_frames(sock, sid, body, max_frame_size) do
    <<chunk::binary-size(^max_frame_size), rest::binary>> = body
    :gen_tcp.send(sock, frame(0x0, 0x0, sid, chunk))
    send_data_frames(sock, sid, rest, max_frame_size)
  end

  defp frame(type, flags, sid, payload) do
    <<byte_size(payload)::24, type::8, flags::8, 0::1, sid::31, payload::binary>>
  end

  # Reads frames until we observe END_STREAM on stream 1 (or socket
  # close). Returns the response struct. Acks SETTINGS along the way so
  # the proxy doesn't stall waiting for them.
  defp drain_response(sock, timeout_ms) do
    deadline = System.monotonic_time(:millisecond) + timeout_ms
    do_drain(sock, deadline, <<>>, HPAX.new(4096), %{status: nil, headers: %{}, body: []})
  end

  defp do_drain(sock, deadline, buf, decoder, acc) do
    case ensure_frame(sock, buf, deadline) do
      {:ok, _len, type, flags, sid, payload, rest} ->
        {decoder, acc, done?} = handle_frame(sock, type, flags, sid, payload, decoder, acc)

        if done? do
          finalize_response(acc)
        else
          do_drain(sock, deadline, rest, decoder, acc)
        end

      :timeout ->
        finalize_response(acc)

      :closed ->
        finalize_response(acc)
    end
  end

  defp handle_frame(sock, 0x4, flags, _sid, _payload, decoder, acc) do
    # SETTINGS — ack non-ack frames
    if (flags &&& 0x1) == 0 do
      :gen_tcp.send(sock, frame(0x4, 0x1, 0, <<>>))
    end

    {decoder, acc, false}
  end

  defp handle_frame(_sock, 0x1, flags, sid, payload, decoder, acc) when sid == 1 do
    {:ok, decoded, decoder1} = HPAX.decode(payload, decoder)

    headers_map =
      Enum.into(decoded, acc.headers, fn {k, v} -> {k, v} end)

    status =
      case List.keyfind(decoded, ":status", 0) do
        {_, v} ->
          case Integer.parse(v) do
            {n, _} -> n
            _ -> acc.status
          end

        _ ->
          acc.status
      end

    end_stream? = (flags &&& 0x1) == 0x1
    {decoder1, %{acc | status: status, headers: headers_map}, end_stream?}
  end

  defp handle_frame(_sock, 0x0, flags, sid, payload, decoder, acc) when sid == 1 do
    end_stream? = (flags &&& 0x1) == 0x1
    {decoder, %{acc | body: [acc.body, payload]}, end_stream?}
  end

  defp handle_frame(_sock, _type, _flags, _sid, _payload, decoder, acc),
    do: {decoder, acc, false}

  defp ensure_frame(sock, buf, deadline) when byte_size(buf) >= 9 do
    <<len::24, type::8, flags::8, _r::1, sid::31, _::binary>> = buf
    needed = 9 + len

    if byte_size(buf) >= needed do
      <<frame_bytes::binary-size(^needed), tail::binary>> = buf
      <<_::binary-size(9), payload::binary>> = frame_bytes
      {:ok, len, type, flags, sid, payload, tail}
    else
      read_more(sock, buf, deadline)
    end
  end

  defp ensure_frame(sock, buf, deadline) do
    read_more(sock, buf, deadline)
  end

  defp read_more(sock, buf, deadline) do
    remaining = max(deadline - System.monotonic_time(:millisecond), 0)

    if remaining == 0 do
      :timeout
    else
      case :gen_tcp.recv(sock, 0, min(remaining, 500)) do
        {:ok, more} -> ensure_frame(sock, buf <> more, deadline)
        {:error, :timeout} -> :timeout
        {:error, _} -> :closed
      end
    end
  end

  defp finalize_response(acc) do
    %{
      status: acc.status,
      headers: acc.headers,
      body: IO.iodata_to_binary(acc.body)
    }
  end

  # ------------------------------------------------------------------
  # h2c capture upstream (minimal H2 server)
  # ------------------------------------------------------------------

  defp start_h2c_capture_upstream(n) do
    {:ok, listen} =
      :gen_tcp.listen(0, [:binary, active: false, reuseaddr: true, ip: {127, 0, 0, 1}])

    {:ok, port} = :inet.port(listen)
    parent = self()
    ref = make_ref()

    task =
      Task.async(fn ->
        send(parent, {ref, :listening})

        case :gen_tcp.accept(listen, 10_000) do
          {:ok, server_sock} ->
            try do
              capture_h2c_streams(server_sock, n)
            rescue
              e -> {:error, {:capture_failed, e}}
            after
              :gen_tcp.close(server_sock)
              :gen_tcp.close(listen)
            end

          err ->
            :gen_tcp.close(listen)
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

  defp capture_h2c_streams(sock, n) do
    {:ok, preface} = :gen_tcp.recv(sock, 24, 5_000)

    unless preface == @h2_preface do
      raise "bad preface: #{inspect(preface)}"
    end

    :ok = :gen_tcp.send(sock, frame(0x4, 0, 0, <<>>))

    decoder = HPAX.new(4096)
    do_capture(sock, n, %{}, decoder, <<>>)
  end

  defp do_capture(_sock, 0, acc, _dec, _buf), do: Map.values(acc)

  defp do_capture(sock, n, acc, decoder, buf) do
    case capture_ensure_frame(sock, buf) do
      {:ok, frame_bytes, rest} ->
        case parse_capture_frame(frame_bytes) do
          {:headers, sid, end_stream?, header_block} ->
            {:ok, decoded, decoder1} = HPAX.decode(header_block, decoder)
            map = Enum.into(decoded, %{})

            updated =
              Map.update(
                acc,
                sid,
                %{headers: map, data: <<>>},
                fn s -> %{s | headers: Map.merge(s.headers, map)} end
              )

            if end_stream? do
              send_capture_200(sock, sid)

              if map_size(updated) >= n do
                Map.values(updated)
              else
                do_capture(sock, n - 1, updated, decoder1, rest)
              end
            else
              do_capture(sock, n, updated, decoder1, rest)
            end

          {:data, sid, end_stream?, payload} ->
            updated =
              Map.update(
                acc,
                sid,
                %{headers: %{}, data: payload},
                fn s -> %{s | data: s.data <> payload} end
              )

            if end_stream? do
              send_capture_200(sock, sid)

              if map_size(updated) >= n do
                Map.values(updated)
              else
                do_capture(sock, n - 1, updated, decoder, rest)
              end
            else
              do_capture(sock, n, updated, decoder, rest)
            end

          :ignore ->
            do_capture(sock, n, acc, decoder, rest)
        end

      {:error, reason} ->
        {:error, {:read_failed, reason, Map.values(acc)}}
    end
  end

  defp capture_ensure_frame(sock, buf) when byte_size(buf) >= 9 do
    <<len::24, _t, _f, _r::1, _s::31, _::binary>> = buf
    needed = 9 + len

    if byte_size(buf) >= needed do
      <<frame_bytes::binary-size(^needed), tail::binary>> = buf
      {:ok, frame_bytes, tail}
    else
      case :gen_tcp.recv(sock, needed - byte_size(buf), 5_000) do
        {:ok, more} -> capture_ensure_frame(sock, buf <> more)
        err -> err
      end
    end
  end

  defp capture_ensure_frame(sock, buf) do
    case :gen_tcp.recv(sock, 0, 5_000) do
      {:ok, data} -> capture_ensure_frame(sock, buf <> data)
      err -> err
    end
  end

  defp parse_capture_frame(<<len::24, type, flags, _r::1, sid::31, payload::binary-size(len)>>) do
    end_stream? = (flags &&& 0x1) == 0x1

    case type do
      0x1 -> {:headers, sid, end_stream?, payload}
      0x0 -> {:data, sid, end_stream?, payload}
      _ -> :ignore
    end
  end

  defp send_capture_200(sock, sid) do
    body = ~s({"upstream":"ok"})

    {hb, _enc} =
      HPAX.encode(
        [
          {:store, ":status", "200"},
          {:store, "content-type", "application/json"},
          {:store, "content-length", to_string(byte_size(body))}
        ],
        HPAX.new(4096)
      )

    hb_bin = IO.iodata_to_binary(hb)

    hdr_frame = frame(0x1, 0x4, sid, hb_bin)
    data_frame = frame(0x0, 0x1, sid, body)
    :gen_tcp.send(sock, hdr_frame <> data_frame)
  end

  # ------------------------------------------------------------------
  # Mock fixture helpers (mirror streaming_body_matcher_under_cap_test)
  # ------------------------------------------------------------------

  defp create_mock(tenant_id, attrs, api_key) do
    url = "#{@phoenix_base_url}/tenants/#{tenant_id}/tests"

    attrs_with_defaults =
      Map.merge(
        %{tenant_id: tenant_id, type: "mock", enabled: true, priority: 1, status_code: 200},
        attrs
      )

    body = Jason.encode!(%{data: %{type: "test", attributes: attrs_with_defaults}})

    case Req.post(url, body: body, headers: auth_headers(api_key)) do
      {:ok, %{status: status, body: response_body}} when status in [200, 201] ->
        {:ok, %{id: get_in(response_body, ["data", "id"])}}

      {:ok, %{status: status, body: body}} ->
        Logger.error("Failed to create mock: status=#{status}, body=#{inspect(body)}")
        {:error, body}

      {:error, error} ->
        Logger.error("Failed to create mock: #{inspect(error)}")
        {:error, error}
    end
  end

  defp delete_test(tenant_id, test_id, api_key) do
    url = "#{@phoenix_base_url}/tenants/#{tenant_id}/tests/#{test_id}"
    Req.delete(url, headers: auth_headers(api_key))
    :ok
  end

  defp cleanup_all_tests(tenant_id, api_key) do
    url = "#{@phoenix_base_url}/tenants/#{tenant_id}/tests"

    case Req.get(url, headers: auth_headers(api_key)) do
      {:ok, %{status: 200, body: %{"data" => tests}}} ->
        Enum.each(tests, fn %{"id" => id} -> delete_test(tenant_id, id, api_key) end)

      _ ->
        :ok
    end
  end

  defp auth_headers(api_key) do
    [
      {"authorization", "Bearer #{api_key}"},
      {"content-type", "application/vnd.api+json"}
    ]
  end
end

ExUnit.run()
