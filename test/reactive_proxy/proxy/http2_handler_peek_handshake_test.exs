defmodule ReactiveProxy.Proxy.Http2HandlerPeekHandshakeTest do
  @moduledoc """
  The HEADERS-peek loop in `Http2Handler.attempt_streaming_forward/4` is the
  H2 endpoint for every forward-door H2 connection until the first HEADERS
  arrives. RFC 9113 §6.5.3: a SETTINGS frame MUST be acknowledged
  immediately — and a client that completes the handshake before opening a
  stream (h2spec, strict nghttp2-based tooling) waits for that ACK before
  it sends any request. Until 2026-08-23 the peek loop answered only PINGs
  inline and left the SETTINGS ACK to the codec, which never ran because the
  request never came: finding F13, 43 of 44 h2spec `generic` cases timing
  out on the forward door. This file pins the handshake half of the fix;
  `H2HolderCodecTest` pins the no-double-ACK half.
  """
  use ExUnit.Case, async: false

  alias ReactiveProxy.Proxy.Http2Handler
  alias ReactiveProxy.Proxy.Streaming.H2FrameRouter

  setup do
    ReactiveProxy.TestHelpers.checkout_proxy_repos!()
    :ok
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
    <<byte_size(payload)::24, type::8, flags::8, 0::1, stream_id::31, payload::binary>>
  end

  # Every frame the peer sends within `timeout_ms` of silence.
  defp recv_frames(sock, timeout_ms) do
    recv_frames(sock, timeout_ms, H2FrameRouter.new(), [])
  end

  defp recv_frames(sock, timeout_ms, router, acc) do
    case :gen_tcp.recv(sock, 0, timeout_ms) do
      {:ok, bytes} ->
        {:ok, frames, router} = H2FrameRouter.feed(router, bytes)
        recv_frames(sock, timeout_ms, router, acc ++ frames)

      # A refusal sends its GOAWAY and then closes, so the frames already
      # read are the answer.
      {:error, reason} when reason in [:timeout, :closed] ->
        acc
    end
  end

  # Runs the dispatcher the way the plain h2c listener does
  # (`HttpProxyServer.handle_http2_connection/4`): preface already validated,
  # no tenant, everything after the preface in `:remaining_data`.
  defp start_dispatcher(server_sock, remaining_data) do
    parent = self()

    pid =
      spawn_link(fn ->
        receive do
          :start ->
            result =
              Http2Handler.dispatch_streaming_or_handle(server_sock, nil,
                protocol: :http2_prior_knowledge,
                remaining_data: remaining_data,
                connection_id: nil,
                client_ip: "127.0.0.1",
                user_id: nil,
                ip_auth_info: %{},
                auth_info: %{},
                socket_type: :gen_tcp,
                settings_sent: false
              )

            send(parent, {:dispatcher_done, result})
        end
      end)

    :ok = :gen_tcp.controlling_process(server_sock, pid)
    send(pid, :start)
    pid
  end

  test "the client's SETTINGS is ACKed during the HEADERS peek, before any request" do
    {client, server} = loopback_pair()
    Process.flag(:trap_exit, true)

    # The listener hands the dispatcher whatever followed the preface in the
    # first read; h2spec writes preface + SETTINGS in one go.
    client_settings = encode_frame(0x4, 0x0, 0, <<>>)
    _pid = start_dispatcher(server, client_settings)

    # Server preface: SETTINGS, its WINDOW_UPDATE lift — and now the ACK.
    # No HEADERS has been sent and none will be.
    frames = recv_frames(client, 1_000)

    assert [{:settings, false, _}, {:window_update, 0, _} | rest] = frames,
           "expected the server preface first, got #{inspect(frames)}"

    assert [{:settings, true, []}] == rest,
           "the peek loop must ACK the client's SETTINGS without waiting for HEADERS; " <>
             "after the preface it sent #{inspect(rest)}"

    # A second SETTINGS mid-peek (h2spec's 6.5.x cases do this before any
    # stream) is ACKed the same way.
    :ok = :gen_tcp.send(client, encode_frame(0x4, 0x0, 0, <<0x3::16, 100::32>>))
    assert [{:settings, true, []}] == recv_frames(client, 1_000)

    # ACK the server's SETTINGS — acknowledging ours is already done, so the
    # handshake completes from the client's point of view; it would now send
    # HEADERS. We hang up instead, which the dispatcher reports as a closed
    # peek (info-level; the client went away before asking for anything).
    :ok = :gen_tcp.send(client, encode_frame(0x4, 0x1, 0, <<>>))
    :gen_tcp.close(client)

    assert_receive {:dispatcher_done, {:error, {:recv_for_headers, :closed}}}, 5_000
  end

  test "PING during the peek is still answered inline alongside the SETTINGS ACK" do
    {client, server} = loopback_pair()
    Process.flag(:trap_exit, true)

    # Nothing after the preface in the first read this time.
    _pid = start_dispatcher(server, <<>>)

    assert [{:settings, false, _}, {:window_update, 0, _}] = recv_frames(client, 1_000)

    :ok =
      :gen_tcp.send(
        client,
        encode_frame(0x4, 0x0, 0, <<>>) <> encode_frame(0x6, 0x0, 0, "h2spec!!")
      )

    assert [{:settings, true, []}, {:ping, true, "h2spec!!"}] == recv_frames(client, 1_000)

    :gen_tcp.close(client)
    assert_receive {:dispatcher_done, {:error, {:recv_for_headers, :closed}}}, 5_000
  end

  describe "SETTINGS values are validated before they are ACKed (RFC 9113 §6.5.2)" do
    # An ACK asserts the settings were applied (§6.5.3). ACKing a value we
    # are required to reject tells the peer two contradictory things, and
    # made the forward door disagree with the reverse door — which has no
    # peek — on h2spec's 6.5.2 cases (F15).
    for {name, payload, code} <- [
          {"ENABLE_PUSH other than 0/1", <<0x2::16, 2::32>>, 0x1},
          {"MAX_FRAME_SIZE below 2^14", <<0x5::16, 1::32>>, 0x1},
          {"INITIAL_WINDOW_SIZE above 2^31-1", <<0x4::16, 2_147_483_648::32>>, 0x3}
        ] do
      test "#{name} is refused with GOAWAY, not ACKed" do
        {client, server} = loopback_pair()
        Process.flag(:trap_exit, true)

        _pid = start_dispatcher(server, encode_frame(0x4, 0x0, 0, unquote(payload)))

        frames = recv_frames(client, 1_000)

        refute Enum.any?(frames, &match?({:settings, true, _}, &1)),
               "an invalid SETTINGS must not be ACKed; got #{inspect(frames)}"

        # PROTOCOL_ERROR / FLOW_CONTROL_ERROR from the validator itself —
        # not the generic HTTP_1_1_REQUIRED refusal code.
        assert Enum.any?(frames, &match?({:goaway, _, unquote(code), _}, &1)),
               "expected GOAWAY(#{unquote(code)}), got #{inspect(frames)}"

        assert_receive {:dispatcher_done, {:error, {:invalid_settings, unquote(code), _}}}, 5_000

        :gen_tcp.close(client)
      end
    end
  end
end
