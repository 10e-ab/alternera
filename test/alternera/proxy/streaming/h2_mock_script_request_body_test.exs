defmodule Alternera.Proxy.Streaming.H2MockScriptRequestBodyTest do
  # H2 half of `H1MockScriptRequestBodyTest`: a mock whose response script
  # reads `req.body` holds the stream until END_STREAM, up to the tenant's
  # `body_match_max_bytes`, so the script sees the DATA frames, though no
  # condition needs the body and body matching is off. A body that cannot be
  # held (over the cap) is not read, and the script gets nil.
  use Alternera.DataCase, async: true

  @moduletag :use_traffic_repo

  import Alternera.TestHelpers

  alias Alternera.Proxy.Streaming.{H2FrameRouter, H2HolderCodec, H2HpackCodecPair}
  alias Alternera.SettingsCache
  alias Alternera.Testing.{Test, TestMatcher}

  @echo ~s|if req.body == nil then return "unread" end return "got:" .. req.body|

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
        # The test's caller chain (`spawn_link/1` sets none), so the codec
        # reaches the test's sandbox connection and its own settings cache
        # and pipeline engine instances.
        Process.put(:"$callers", [parent])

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

  defp create_mock(tenant, script) do
    Test
    |> Ash.Changeset.for_create(:create, %{
      tenant_id: tenant.id,
      name: "POST /h2-echo",
      type: :mock,
      enabled: true,
      priority: 100,
      conditions: %{
        "1" => %{
          "type" => "path",
          "pattern" => "/h2-echo",
          "operator" => "equals",
          "enabled" => true
        }
      },
      status_code: 200,
      response_text_body: "stored",
      response_script: script
    })
    |> Ash.create!(authorize?: false, tenant: tenant.id)

    :ok = TestMatcher.invalidate_test_list_cache(tenant.id)
    :ok = TestMatcher.invalidate_host_no_match_cache(tenant.id)
  end

  # Sends HEADERS (no END_STREAM) then DATA (END_STREAM) and returns the
  # body of the mock the codec serves.
  defp post_body(tenant, body) do
    {test_sock, ps} = start_codec(tenant.id)

    request_headers = [
      {":method", "POST"},
      {":scheme", "http"},
      {":authority", "h2.echo"},
      {":path", "/h2-echo"},
      {"content-type", "application/json"},
      {"content-length", Integer.to_string(byte_size(body))}
    ]

    {:ok, header_block, _} =
      H2HpackCodecPair.encode(H2HpackCodecPair.new(4096, 4096), request_headers)

    :ok = :gen_tcp.send(test_sock, encode_frame(0x1, 0x4, 1, header_block))
    :ok = :gen_tcp.send(test_sock, encode_frame(0x0, 0x1, 1, body))

    {{:headers, 1, false, true, _block}, ps} = recv_content_frame(test_sock, ps)
    served = recv_data(test_sock, ps, <<>>)

    :gen_tcp.close(test_sock)
    served
  end

  defp recv_data(sock, ps, acc) do
    case recv_content_frame(sock, ps) do
      {{:data, 1, true, data, _size}, _ps} -> acc <> data
      {{:data, 1, false, data, _size}, ps} -> recv_data(sock, ps, acc <> data)
    end
  end

  test "a script that reads req.body sees the DATA frames" do
    tenant = create_tenant()
    create_mock(tenant, @echo)

    assert post_body(tenant, ~s({"order":7})) == ~s(got:{"order":7})
  end

  test "a body over body_match_max_bytes is not held: req.body is nil" do
    tenant = create_tenant()
    create_mock(tenant, @echo)

    tenant =
      tenant
      |> Ash.Changeset.for_update(:update, %{body_match_max_bytes: 16}, authorize?: false)
      |> Ash.update!(authorize?: false)

    SettingsCache.update_tenant_settings_sync(tenant.id, tenant)

    assert post_body(tenant, String.duplicate("x", 64)) == "unread"
  end
end
