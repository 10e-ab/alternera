Code.require_file("system_test/support/system_test_bootstrap.ex")
Code.require_file("system_test/support/streaming_raw_upstream_helper.ex")
Code.require_file("system_test/support/remote_telemetry.ex")
ReactiveProxy.SystemTest.Bootstrap.start()

ExUnit.start(autorun: false)

defmodule ReactiveProxy.SystemTest.StreamingH2BodyMatcherOverCapTest do
  @moduledoc """
  H2 over-cap partial-flush — analogue of the H1 over-cap URL-mock case
  in `streaming_body_matcher_over_cap_url_mock_test.exs`.

  Phase B's eligibility gate (`H2Codec.phase_b_eligible?/3`) admits a
  request when the advertised `content-length` is ≤ the inspection
  cap. The IB still feeds the **decoded** body view; for compressed
  payloads (gzip/deflate/br/zstd) the decompressed size can exceed the
  cap mid-stream even though `content-length ≤ cap`. The IB transitions
  to `:over_cap`; this test verifies that:

    * matchers are skipped (`:skipped` telemetry, reason `:over_cap`),
    * with no URL match, the byte-faithful body still reaches upstream
      via the early `flush_phase_b/2` path, and
    * with a URL-only mock match, the mock fires mid-stream and the
      upstream sees zero HEADERS/DATA (only the proxy's preface +
      initial SETTINGS).
  """
  use ExUnit.Case, async: false
  require Logger
  import Bitwise

  @moduletag :system_test
  @moduletag :streaming

  alias ReactiveProxy.SystemTest.RemoteTelemetry
  alias ReactiveProxy.SystemTest.StreamingRawUpstreamHelper, as: BF
  alias ReactiveProxy.SystemTest.SystemTestHelper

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

    # Body-matcher mock active for the whole file: drives
    # `body_inspection_required: true` (and therefore
    # `inspection_buffer: :allocate` for streams advertising a
    # content-length within the cap). The matcher itself never fires
    # — `$.action == "__never_match__"` — so the over-cap path
    # uniformly skips body evaluation.
    {:ok, body_matcher_mock} =
      create_mock(
        @tenant_id,
        %{
          name: "H2 over-cap inspection driver (never fires)",
          conditions: %{
            "url" => %{
              "type" => "url",
              "operator" => "contains",
              "pattern" => "/api/h2-over-cap-driver"
            },
            "request_body_json" => %{
              "type" => "request_body_json",
              "operator" => "json_path",
              "json_path" => "$.action",
              "expected_value" => "__never_match__"
            }
          },
          status_code: 200,
          response_text_body: ~s({"never":"fires"})
        },
        api_key
      )

    on_exit(fn ->
      cleanup_all_tests(@tenant_id, api_key)
      tenant = SystemTestHelper.get_system_test_tenant()
      SystemTestHelper.update_tenant_inbound_protocol(tenant, :http1)
      SystemTestHelper.update_tenant_outbound_protocol(tenant, :auto)
    end)

    on_exit(fn -> delete_test(@tenant_id, body_matcher_mock.id, api_key) end)

    Process.sleep(300)

    {:ok, api_key: api_key}
  end

  setup do
    handler_id = "streaming-h2-over-cap-#{:erlang.unique_integer([:positive])}"

    RemoteTelemetry.attach(
      handler_id,
      [
        [:reactive_proxy, :streaming, :body_inspection, :skipped],
        [:reactive_proxy, :streaming, :body_inspection, :buffered],
        [:reactive_proxy, :streaming, :phase_b, :over_cap_dispatched]
      ]
    )

    on_exit(fn -> RemoteTelemetry.detach(handler_id) end)
    _ = RemoteTelemetry.drain(0)

    {:ok, handler_id: handler_id}
  end

  test "h2c gzipped POST whose decoded body exceeds cap → matchers skipped, body forwarded to upstream",
       %{api_key: api_key} do
    mock_path = "/api/h2-over-cap-noflush-#{System.unique_integer([:positive])}"

    # Add a URL-only mock that won't match this path, so a `no_mock`
    # decision is reached on the over-cap dispatch (forces the
    # `flush_phase_b` early-flush branch, not the mock branch).
    {:ok, decoy_mock} =
      create_mock(
        @tenant_id,
        %{
          name: "Decoy URL mock that won't match #{mock_path}",
          conditions: %{
            "url" => %{
              "type" => "url",
              "operator" => "contains",
              "pattern" => "/api/will-never-match-this-#{System.unique_integer([:positive])}"
            }
          },
          status_code: 200,
          response_text_body: "decoy"
        },
        api_key
      )

    on_exit(fn -> delete_test(@tenant_id, decoy_mock.id, api_key) end)
    Process.sleep(300)

    # Build a 1.5 MB plaintext payload, gzip-compress it. Compressed
    # bytes will be far below the 1 MiB cap (very repetitive content
    # compresses ~1000:1) so `phase_b_eligible?` admits the stream;
    # the IB transitions to :over_cap as decompression crosses the
    # cap mid-stream.
    plaintext = :binary.copy("a", 1_500_000)
    gzipped = :zlib.gzip(plaintext)

    assert byte_size(gzipped) < 1_048_576,
           "compressed body must fit under cap so phase_b_eligible? admits it"

    {upstream_port, server_task} = start_h2c_capture_upstream(1)

    {:ok, sock} = BF.connect_proxy()

    response =
      h2c_post(
        sock,
        authority: "127.0.0.1:#{upstream_port}",
        path: mock_path,
        body: gzipped,
        content_encoding: "gzip"
      )

    :gen_tcp.close(sock)

    refute response.body =~ "fires" or response.body =~ "decoy",
           "Mock should not have fired on no-match path: #{inspect(response.body)}"

    captured = Task.await(server_task, 15_000)

    assert is_list(captured) and captured != [],
           "Upstream did not receive the request: #{inspect(captured)}"

    [first | _] = captured

    assert first.data == gzipped,
           """
           Gzipped DATA did not reach upstream byte-faithfully —
           early flush_phase_b path dropped or duplicated bytes.

           Sent: #{byte_size(gzipped)} compressed bytes
           Got:  #{byte_size(first.data)} bytes
           """

    events = drain_telemetry_until_skipped(2_000)

    skipped =
      Enum.find(events, fn
        {[:reactive_proxy, :streaming, :body_inspection, :skipped], _, _} -> true
        _ -> false
      end)

    assert skipped != nil,
           "Expected [:reactive_proxy, :streaming, :body_inspection, :skipped] event"

    {_event, _measurements, metadata} = skipped
    assert metadata[:reason] == :over_cap

    dispatched =
      Enum.find(events, fn
        {[:reactive_proxy, :streaming, :phase_b, :over_cap_dispatched], _, m} ->
          m[:outcome] == :flush

        _ ->
          false
      end)

    assert dispatched != nil,
           "Expected over_cap_dispatched(outcome: :flush) — proves the new mid-stream early flush path ran"
  end

  test "h2c gzipped POST with URL-only mock match → mock fires at HEADERS; upstream sentinel sees no HEADERS/DATA",
       %{api_key: _api_key} = ctx do
    # URL-only mocks match at HEADERS-received time in
    # `H2HolderCodec.dispatch_after_rules/3` (TestExecutor invoked with
    # empty body). The match short-circuits to `serve_mock_stream`
    # before the stream is deferred for Phase B body inspection, so the
    # request body is never read and the upstream is never contacted —
    # even when the body would have decoded past the inspection cap.
    #
    # This test exercises the short-circuit on an over-cap-sized
    # gzipped body to prove the body bytes never leak upstream. The
    # earlier-version of this test asserted `:over_cap_dispatched`
    # telemetry expecting the mock to fire from `flush_deferred_overcap`;
    # that path is unreachable because a URL-only match at HEADERS
    # always wins. See the `dispatch_after_rules` / `flush_deferred_overcap`
    # comments in `lib/reactive_proxy/proxy/streaming/h2_holder_codec.ex`.
    mock_path = "/api/h2-over-cap-urlmock-#{System.unique_integer([:positive])}"
    mock_body = ~s({"mock":"h2_overcap_url_fired"})

    {:ok, mock} =
      create_mock(
        @tenant_id,
        %{
          name: "H2 URL-only mock for over-cap #{mock_path}",
          conditions: %{
            "url" => %{"type" => "url", "operator" => "contains", "pattern" => mock_path}
          },
          status_code: 200,
          response_text_body: mock_body,
          response_headers: %{"content-type" => "application/json"}
        },
        ctx.api_key
      )

    on_exit(fn -> delete_test(@tenant_id, mock.id, ctx.api_key) end)
    Process.sleep(300)

    plaintext = :binary.copy("a", 1_500_000)
    gzipped = :zlib.gzip(plaintext)

    {:ok, sentinel_listen} =
      :gen_tcp.listen(0, [:binary, active: false, reuseaddr: true, ip: {127, 0, 0, 1}])

    {:ok, sentinel_port} = :inet.port(sentinel_listen)

    sentinel_task =
      Task.async(fn ->
        case :gen_tcp.accept(sentinel_listen, 5_000) do
          {:ok, server_sock} ->
            bytes = recv_all(server_sock, 1_500, <<>>)
            :gen_tcp.close(server_sock)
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
        body: gzipped,
        content_encoding: "gzip"
      )

    :gen_tcp.close(sock)

    assert response.status == 200,
           "Expected mock 200; got #{inspect(response.status)} body=#{inspect(response.body)}"

    assert response.body =~ "h2_overcap_url_fired",
           "Mock body missing from response: #{inspect(response.body)}"

    sentinel_result = Task.await(sentinel_task, 8_000)

    case sentinel_result do
      :no_connection ->
        :ok

      {:connected, bytes} ->
        leftover = drop_preface_and_settings(bytes)

        assert leftover == <<>>,
               """
               URL mock did not short-circuit at HEADERS — upstream
               received #{byte_size(leftover)} bytes after preface +
               SETTINGS (HEADERS/DATA expected to NOT be forwarded).
               First bytes: #{inspect(leftover, limit: 80)}
               """
    end
  end

  # ------------------------------------------------------------------
  # h2c reverse-proxy client (raw H2 frames over plain TCP)
  # ------------------------------------------------------------------

  defp h2c_post(sock, opts) do
    authority = Keyword.fetch!(opts, :authority)
    path = Keyword.fetch!(opts, :path)
    body = Keyword.fetch!(opts, :body)
    encoding = Keyword.get(opts, :content_encoding)

    :ok = :gen_tcp.send(sock, @h2_preface)
    :ok = :gen_tcp.send(sock, frame(0x4, 0, 0, <<>>))

    pseudo_headers =
      [
        {:store, ":method", "POST"},
        {:store, ":scheme", "http"},
        {:store, ":authority", authority},
        {:store, ":path", path},
        {:store, "content-type", "application/json"},
        {:store, "content-length", to_string(byte_size(body))}
      ] ++
        if encoding,
          do: [{:store, "content-encoding", encoding}],
          else: []

    {hbf, _enc} = HPAX.encode(pseudo_headers, HPAX.new(4096))
    hbf_bin = IO.iodata_to_binary(hbf)

    :ok = :gen_tcp.send(sock, frame(0x1, 0x4, 1, hbf_bin))
    :ok = send_data_frames(sock, 1, body, 16_384)

    drain_response(sock, 8_000)
  end

  defp send_data_frames(sock, sid, body, max_frame_size) when byte_size(body) <= max_frame_size do
    :gen_tcp.send(sock, frame(0x0, 0x1, sid, body))
  end

  defp send_data_frames(sock, sid, body, max_frame_size) do
    <<chunk::binary-size(^max_frame_size), rest::binary>> = body
    :ok = :gen_tcp.send(sock, frame(0x0, 0x0, sid, chunk))
    send_data_frames(sock, sid, rest, max_frame_size)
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

  defp drop_settings_frames(
         <<len::24, 0x4::8, _flags::8, _r::1, _sid::31, _payload::binary-size(len), rest::binary>>
       ) do
    drop_settings_frames(rest)
  end

  defp drop_settings_frames(rest), do: rest

  defp frame(type, flags, sid, payload) do
    <<byte_size(payload)::24, type::8, flags::8, 0::1, sid::31, payload::binary>>
  end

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
    if (flags &&& 0x1) == 0 do
      :gen_tcp.send(sock, frame(0x4, 0x1, 0, <<>>))
    end

    {decoder, acc, false}
  end

  defp handle_frame(_sock, 0x1, flags, sid, payload, decoder, acc) when sid == 1 do
    {:ok, decoded, decoder1} = HPAX.decode(payload, decoder)

    headers_map = Enum.into(decoded, acc.headers, fn {k, v} -> {k, v} end)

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

  # Drain telemetry events until we observe a `:skipped` event or the
  # deadline expires. Returns the accumulated event list so the caller
  # can also check for sibling events (e.g. over_cap_dispatched).
  defp drain_telemetry_until_skipped(timeout) do
    deadline = System.monotonic_time(:millisecond) + timeout
    do_drain_until_skipped(deadline, [])
  end

  defp do_drain_until_skipped(deadline, acc) do
    remaining = max(deadline - System.monotonic_time(:millisecond), 0)
    events = RemoteTelemetry.drain(min(remaining, 250))
    acc = acc ++ events

    skipped? =
      Enum.any?(acc, fn
        {[:reactive_proxy, :streaming, :body_inspection, :skipped], _, _} -> true
        _ -> false
      end)

    cond do
      skipped? -> acc
      System.monotonic_time(:millisecond) >= deadline -> acc
      true -> do_drain_until_skipped(deadline, acc)
    end
  end

  # ------------------------------------------------------------------
  # Mock fixture helpers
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
