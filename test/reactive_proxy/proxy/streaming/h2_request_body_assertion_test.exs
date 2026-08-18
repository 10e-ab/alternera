defmodule ReactiveProxy.Proxy.Streaming.H2RequestBodyAssertionTest do
  # H2 half of the per-match request-body capture: a mock whose assertions
  # read the request body must be held until END_STREAM so the assertion sees
  # the DATA frames, WITHOUT the tenant-wide body_inspection_required flag
  # (forced off here via the TenantFlags ETS cache).
  use ReactiveProxy.DataCase, async: false

  @moduletag :use_traffic_repo

  import ReactiveProxy.TestHelpers

  alias ReactiveProxy.Proxy.Streaming.{H2FrameRouter, H2HolderCodec, H2HpackCodecPair}
  alias ReactiveProxy.Settings.TenantFlags
  alias ReactiveProxy.SettingsCache
  alias ReactiveProxy.Testing.{Test, TestMatcher}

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

  defp peer_state, do: %{router: H2FrameRouter.new(), pending: []}

  defp recv_one_frame(_sock, %{pending: [frame | rest]} = ps), do: {frame, %{ps | pending: rest}}

  defp recv_one_frame(sock, %{pending: []} = ps) do
    case :gen_tcp.recv(sock, 0, 5_000) do
      {:ok, bytes} ->
        case H2FrameRouter.feed(ps.router, bytes) do
          {:ok, [f | rest], router} -> {f, %{ps | router: router, pending: rest}}
          {:ok, [], router} -> recv_one_frame(sock, %{ps | router: router})
          err -> raise "frame parse failed: #{inspect(err)}"
        end

      err ->
        raise "frame recv failed: #{inspect(err)}"
    end
  end

  defp recv_content_frame(sock, ps) do
    case recv_one_frame(sock, ps) do
      {{:settings, _ack, _}, ps} -> recv_content_frame(sock, ps)
      {{:window_update, _sid, _}, ps} -> recv_content_frame(sock, ps)
      {{:ping, _ack, _}, ps} -> recv_content_frame(sock, ps)
      other -> other
    end
  end

  defp encode_frame(type, flags, stream_id, payload) do
    length = byte_size(payload)
    <<length::24, type::8, flags::8, 0::1, stream_id::31, payload::binary>>
  end

  defp start_codec(tenant_id) do
    {test_sock, codec_sock} = loopback_pair()
    parent = self()

    codec_pid =
      spawn_link(fn ->
        receive do
          :start ->
            result =
              H2HolderCodec.handle_connection(codec_sock,
                tenant_id: tenant_id,
                client_ip: "127.0.0.1",
                upstream_scheme: :http,
                idle_timeout_ms: 10_000
              )

            send(parent, {:codec_done, result})
        end
      end)

    :ok = :gen_tcp.controlling_process(codec_sock, codec_pid)
    send(codec_pid, :start)

    ps = peer_state()
    {{:settings, false, _}, ps} = recv_one_frame(test_sock, ps)
    {{:window_update, 0, _}, ps} = recv_one_frame(test_sock, ps)
    :ok = :gen_tcp.send(test_sock, encode_frame(0x4, 0, 0, <<>>))
    :ok = :gen_tcp.send(test_sock, encode_frame(0x4, 0x1, 0, <<>>))
    {{:settings, true, _}, ps} = recv_one_frame(test_sock, ps)

    {test_sock, ps}
  end

  defp create_mock(tenant, operator) do
    {:ok, _mock} =
      Test
      |> Ash.Changeset.for_create(:create, %{
        tenant_id: tenant.id,
        name: "POST /h2-assert #{operator}",
        type: :mock,
        enabled: true,
        priority: 100,
        conditions: %{
          "1" => %{"type" => "method", "value" => "POST", "enabled" => true},
          "2" => %{
            "type" => "path",
            "pattern" => "/h2-assert",
            "operator" => "equals",
            "enabled" => true
          }
        },
        status_code: 200,
        response_text_body: ~s({"mock":true}),
        assertions: %{
          "request" => %{
            "combinator" => "and",
            "groups" => [],
            "assertions" => [
              %{
                "id" => "assert-body",
                "type" => "request_body",
                "operator" => operator,
                "enabled" => true
              }
            ]
          }
        }
      })
      |> Ash.create(authorize?: false, tenant: tenant.id)

    :ok = TestMatcher.invalidate_test_list_cache(tenant.id)
    :ok = TestMatcher.invalidate_host_no_match_cache(tenant.id)
    TenantFlags.put(tenant.id, %{body_inspection_required: false})
  end

  # Sends HEADERS (no END_STREAM) then DATA (END_STREAM) and returns the
  # decoded response header list of the mock the codec serves.
  defp post_body(tenant, body) do
    {test_sock, ps} = start_codec(tenant.id)

    request_headers = [
      {":method", "POST"},
      {":scheme", "http"},
      {":authority", "h2.assert"},
      {":path", "/h2-assert"},
      {"content-type", "application/json"},
      {"content-length", Integer.to_string(byte_size(body))}
    ]

    {:ok, header_block, _} =
      H2HpackCodecPair.encode(H2HpackCodecPair.new(4096, 4096), request_headers)

    # END_HEADERS only — the body follows in DATA, which is the whole point.
    :ok = :gen_tcp.send(test_sock, encode_frame(0x1, 0x4, 1, header_block))
    :ok = :gen_tcp.send(test_sock, encode_frame(0x0, 0x1, 1, body))

    {{:headers, 1, _end_stream?, true, block}, _ps} = recv_content_frame(test_sock, ps)
    {:ok, decoded, _} = H2HpackCodecPair.decode(H2HpackCodecPair.new(4096, 4096), block)

    :gen_tcp.close(test_sock)
    decoded
  end

  defp header_value(decoded, name) do
    Enum.find_value(decoded, fn {k, v} -> if String.downcase(k) == name, do: v end)
  end

  describe "a mock asserting on the request body over H2" do
    test "sees the DATA frames the client sent" do
      tenant = create_tenant()
      create_mock(tenant, "not_empty")

      decoded = post_body(tenant, ~s({"hello":"h2"}))

      assert header_value(decoded, ":status") == "200"

      assert header_value(decoded, "reactive-proxy-test-result") == "success",
             "expected the request-body assertion to pass, got: #{inspect(decoded)}"
    end

    test "holds the body only up to the tenant's inspection cap" do
      tenant = create_tenant()
      create_mock(tenant, "not_empty")

      # The operator caps inspection buffering at 16 bytes. A larger payload is
      # streamed rather than held, so the assertion evaluates without it — the
      # point being that the cap is the OPERATOR's, not a hardcoded 1 MiB.
      {:ok, tenant} =
        tenant
        |> Ash.Changeset.for_update(:update, %{body_inspect_max_bytes: 16}, authorize?: false)
        |> Ash.update(authorize?: false)

      SettingsCache.update_tenant_settings_sync(tenant.id, tenant)

      decoded = post_body(tenant, ~s({"well":"over the sixteen byte cap"}))

      assert header_value(decoded, "reactive-proxy-test-result") == "failure",
             "expected the over-cap body to be streamed, not buffered, got: #{inspect(decoded)}"
    end

    test "still fails when the payload contradicts the assertion" do
      tenant = create_tenant()
      create_mock(tenant, "is_empty")

      decoded = post_body(tenant, ~s({"hello":"h2"}))

      assert header_value(decoded, "reactive-proxy-test-result") == "failure",
             "expected is_empty to fail against a real payload, got: #{inspect(decoded)}"
    end
  end
end
