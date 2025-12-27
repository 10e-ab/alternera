defmodule ReactiveProxy.Integration.WebSocketProxyTest do
  @moduledoc """
  Integration tests for WebSocket proxy functionality.
  Tests WebSocket upgrade, message forwarding, and connection management.

  These tests require:
  1. The proxy server running on port 8888
  2. Access to echo.websocket.org (which may not be available)

  Run with: MIX_ENV=test mix test test/integration/websocket_proxy_test.exs --include integration
  """
  use ReactiveProxy.IntegrationCase, async: false
  require Logger

  alias ReactiveProxy.Accounts.{ProxyUser, Tenant}
  alias ReactiveProxy.Proxy.{WebSocketMessage, WebSocketSession}

  @moduletag :integration
  # Skip by default since these require an external echo server
  @moduletag :skip

  @proxy_host "localhost"
  @proxy_port 8888
  @test_timeout 10_000

  setup do
    # Create test tenant
    {:ok, tenant} =
      Tenant.create(
        %{name: "WebSocket Test Tenant #{System.unique_integer([:positive])}"},
        authorize?: false
      )

    # Create proxy user for authentication
    {:ok, proxy_user} =
      ProxyUser.create(
        %{
          tenant_id: tenant.id,
          display_name: "WS Test User",
          auth_mode: :basic,
          active: true
        },
        authorize?: false,
        tenant: tenant.id
      )

    auth_header = build_auth_header(proxy_user.username, proxy_user.password)

    on_exit(fn ->
      # Cleanup - delete in correct order due to foreign keys
      Ash.bulk_destroy!(WebSocketMessage, :destroy, %{}, authorize?: false, tenant: tenant.id)
      Ash.bulk_destroy!(WebSocketSession, :destroy, %{}, authorize?: false, tenant: tenant.id)
      Ash.destroy!(tenant, authorize?: false)
    end)

    {:ok, tenant: tenant, auth_header: auth_header, proxy_user: proxy_user}
  end

  describe "WebSocket upgrade" do
    @tag :websocket
    test "successfully upgrades HTTP connection to WebSocket", %{auth_header: auth_header} do
      # Use a public WebSocket echo server for testing
      target_host = "echo.websocket.org"

      # Connect to proxy
      {:ok, socket} =
        :gen_tcp.connect(
          String.to_charlist(@proxy_host),
          @proxy_port,
          [:binary, active: false, packet: :raw]
        )

      # Send WebSocket upgrade request through proxy
      upgrade_request = build_websocket_upgrade_request(target_host, auth_header)
      :ok = :gen_tcp.send(socket, upgrade_request)

      # Receive upgrade response
      {:ok, response} = :gen_tcp.recv(socket, 0, @test_timeout)

      # Verify upgrade was successful
      assert String.contains?(response, "101 Switching Protocols")
      assert String.contains?(response, "Upgrade: websocket")
      assert String.contains?(response, "Connection: Upgrade")

      # Verify session was recorded
      Process.sleep(100)
      sessions = Ash.read!(WebSocketSession, authorize?: false)
      assert not Enum.empty?(sessions)

      session = hd(sessions)
      assert session.upstream_host == target_host
      assert session.status == "connected"

      :gen_tcp.close(socket)
    end

    @tag :websocket
    test "rejects WebSocket upgrade without authentication" do
      target_host = "echo.websocket.org"

      {:ok, socket} =
        :gen_tcp.connect(
          String.to_charlist(@proxy_host),
          @proxy_port,
          [:binary, active: false, packet: :raw]
        )

      # Send upgrade request without auth
      upgrade_request = build_websocket_upgrade_request(target_host, nil)
      :ok = :gen_tcp.send(socket, upgrade_request)

      # Should receive authentication required response
      {:ok, response} = :gen_tcp.recv(socket, 0, @test_timeout)
      assert String.contains?(response, "407 Proxy Authentication Required")

      :gen_tcp.close(socket)
    end
  end

  describe "WebSocket message forwarding" do
    @tag :websocket
    test "forwards text messages between client and server", %{auth_header: auth_header} do
      # Skip if echo server is not available
      case check_echo_server_available() do
        false ->
          skip("Echo WebSocket server not available")

        true ->
          {:ok, socket} = establish_websocket_connection("echo.websocket.org", auth_header)

          # Send text message
          test_message = "Hello WebSocket!"
          frame = build_websocket_frame(:text, test_message)
          :ok = :gen_tcp.send(socket, frame)

          # Receive echo response
          {:ok, response} = :gen_tcp.recv(socket, 0, @test_timeout)
          {:ok, decoded} = decode_websocket_frame(response)

          # Text frame
          assert decoded.opcode == 1
          assert decoded.payload == test_message

          # Verify messages were recorded
          Process.sleep(100)
          messages = Ash.read!(WebSocketMessage, authorize?: false)
          # One sent, one received
          assert length(messages) >= 2

          # Send close frame
          close_frame = build_websocket_frame(:close, <<3, 232, "Normal closure"::binary>>)
          :ok = :gen_tcp.send(socket, close_frame)

          :gen_tcp.close(socket)
      end
    end

    @tag :websocket
    test "handles ping/pong frames", %{auth_header: auth_header} do
      case check_echo_server_available() do
        false ->
          skip("Echo WebSocket server not available")

        true ->
          {:ok, socket} = establish_websocket_connection("echo.websocket.org", auth_header)

          # Send ping frame
          ping_frame = build_websocket_frame(:ping, "ping")
          :ok = :gen_tcp.send(socket, ping_frame)

          # Should receive pong response
          {:ok, response} = :gen_tcp.recv(socket, 0, @test_timeout)
          {:ok, decoded} = decode_websocket_frame(response)

          # Pong frame
          assert decoded.opcode == 10

          :gen_tcp.close(socket)
      end
    end
  end

  describe "WebSocket session management" do
    @tag :websocket
    test "tracks connection statistics", %{auth_header: auth_header} do
      case check_echo_server_available() do
        false ->
          skip("Echo WebSocket server not available")

        true ->
          {:ok, socket} = establish_websocket_connection("echo.websocket.org", auth_header)

          # Send multiple messages
          for i <- 1..5 do
            message = "Message #{i}"
            frame = build_websocket_frame(:text, message)
            :ok = :gen_tcp.send(socket, frame)
            Process.sleep(50)
          end

          # Wait for messages to be processed and recorded
          Process.sleep(500)

          # Check session statistics
          sessions = Ash.read!(WebSocketSession, authorize?: false)
          assert not Enum.empty?(sessions)

          session = hd(sessions)
          assert session.messages_sent > 0
          assert session.messages_received > 0
          assert session.bytes_sent > 0
          assert session.bytes_received > 0

          :gen_tcp.close(socket)
      end
    end

    @tag :websocket
    test "records session closure", %{auth_header: auth_header} do
      case check_echo_server_available() do
        false ->
          skip("Echo WebSocket server not available")

        true ->
          {:ok, socket} = establish_websocket_connection("echo.websocket.org", auth_header)

          # Send close frame with code and reason
          close_frame = build_websocket_frame(:close, <<3, 232, "Test closure"::binary>>)
          :ok = :gen_tcp.send(socket, close_frame)

          # Wait for close processing
          Process.sleep(500)

          sessions = Ash.read!(WebSocketSession, authorize?: false)
          assert not Enum.empty?(sessions)

          session = hd(sessions)
          assert session.status == "closed"
          assert session.close_code == 1000
          assert session.disconnected_at != nil

          :gen_tcp.close(socket)
      end
    end
  end

  # Helper functions

  defp build_auth_header(username, password) do
    credentials = Base.encode64("#{username}:#{password}")
    "Basic #{credentials}"
  end

  defp build_websocket_upgrade_request(host, auth_header) do
    headers = [
      "GET / HTTP/1.1",
      "Host: #{host}",
      "Upgrade: websocket",
      "Connection: Upgrade",
      "Sec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==",
      "Sec-WebSocket-Version: 13"
    ]

    headers =
      if auth_header do
        headers ++ ["Proxy-Authorization: #{auth_header}"]
      else
        headers
      end

    Enum.join(headers, "\r\n") <> "\r\n\r\n"
  end

  defp establish_websocket_connection(host, auth_header) do
    {:ok, socket} =
      :gen_tcp.connect(
        String.to_charlist(@proxy_host),
        @proxy_port,
        [:binary, active: false, packet: :raw]
      )

    upgrade_request = build_websocket_upgrade_request(host, auth_header)
    :ok = :gen_tcp.send(socket, upgrade_request)

    {:ok, response} = :gen_tcp.recv(socket, 0, @test_timeout)

    if String.contains?(response, "101 Switching Protocols") do
      {:ok, socket}
    else
      :gen_tcp.close(socket)
      {:error, :upgrade_failed}
    end
  end

  defp build_websocket_frame(type, payload) do
    opcode =
      case type do
        :text -> 1
        :binary -> 2
        :close -> 8
        :ping -> 9
        :pong -> 10
      end

    payload_size = byte_size(payload)

    # Simple frame construction (client must mask)
    mask_key = :crypto.strong_rand_bytes(4)
    masked_payload = mask_payload(payload, mask_key)

    if payload_size < 126 do
      <<1::1, 0::3, opcode::4, 1::1, payload_size::7, mask_key::binary-4, masked_payload::binary>>
    else
      # For larger payloads (simplified, only handling < 65536 bytes)
      <<1::1, 0::3, opcode::4, 1::1, 126::7, payload_size::16, mask_key::binary-4,
        masked_payload::binary>>
    end
  end

  defp mask_payload(payload, mask_key) do
    mask_bytes = :binary.bin_to_list(mask_key)
    payload_bytes = :binary.bin_to_list(payload)

    masked =
      Enum.with_index(payload_bytes)
      |> Enum.map(fn {byte, i} ->
        mask_byte = Enum.at(mask_bytes, rem(i, 4))
        :erlang.bxor(byte, mask_byte)
      end)

    :binary.list_to_bin(masked)
  end

  defp decode_websocket_frame(data) do
    <<fin::1, _rsv::3, opcode::4, masked::1, payload_len::7, rest::binary>> = data

    {payload_size, rest} =
      case payload_len do
        126 ->
          <<size::16, r::binary>> = rest
          {size, r}

        127 ->
          <<size::64, r::binary>> = rest
          {size, r}

        size ->
          {size, rest}
      end

    {payload, _rest} =
      if masked == 1 do
        <<mask_key::binary-4, masked_payload::binary-size(payload_size), r::binary>> = rest
        {mask_payload(masked_payload, mask_key), r}
      else
        <<payload::binary-size(payload_size), r::binary>> = rest
        {payload, r}
      end

    {:ok,
     %{
       fin: fin,
       opcode: opcode,
       masked: masked,
       payload: payload,
       payload_size: payload_size
     }}
  rescue
    _ -> {:error, :invalid_frame}
  end

  defp check_echo_server_available do
    # Try to connect directly to echo server to check if it's available
    case :gen_tcp.connect(~c"echo.websocket.org", 80, [:binary, active: false], 1000) do
      {:ok, socket} ->
        :gen_tcp.close(socket)
        true

      {:error, _} ->
        false
    end
  end

  defp skip(message) do
    Logger.info("Skipping test: #{message}")
    :ok
  end
end
