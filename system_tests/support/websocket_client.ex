defmodule ReactiveProxy.SystemTest.WebSocketClient do
  @moduledoc """
  Simple WebSocket client helper for system tests.
  Handles WebSocket connections through the HTTP proxy using raw socket and manual frame encoding.
  """

  require Logger

  @proxy_host "127.0.0.1"
  @proxy_port 8888
  @default_timeout 10_000

  @doc """
  Connect to a WebSocket server through the proxy.

  ## Options
    - `:host` - Target WebSocket host (required)
    - `:port` - Target WebSocket port (required)
    - `:path` - WebSocket path (default: "/")
    - `:client_ip` - Source IP for proxy auth (default: {127, 0, 0, 3})
    - `:timeout` - Connection timeout in ms (default: 10000)

  ## Returns
    - `{:ok, conn}` - WebSocket connection map
    - `{:error, reason}`
  """
  def connect(opts) do
    host = Keyword.fetch!(opts, :host)
    port = Keyword.fetch!(opts, :port)
    path = Keyword.get(opts, :path, "/")
    client_ip = Keyword.get(opts, :client_ip, {127, 0, 0, 3})
    timeout = Keyword.get(opts, :timeout, @default_timeout)

    # First establish TCP connection to proxy
    tcp_opts = [:binary, active: false, ip: client_ip]

    with {:ok, socket} <- :gen_tcp.connect(~c"#{@proxy_host}", @proxy_port, tcp_opts, timeout),
         :ok <- send_connect_request(socket, host, port),
         {:ok, _response} <- receive_connect_response(socket, timeout),
         {:ok, conn} <- upgrade_to_websocket(socket, host, port, path, timeout) do
      {:ok, conn}
    else
      {:error, reason} -> {:error, reason}
    end
  end

  @doc """
  Send a text message over the WebSocket connection.
  """
  def send_text(conn, message) do
    frame = encode_text_frame(message)

    case :gen_tcp.send(conn.socket, frame) do
      :ok -> {:ok, conn}
      {:error, reason} -> {:error, reason}
    end
  end

  @doc """
  Send a binary message over the WebSocket connection.
  """
  def send_binary(conn, data) do
    frame = encode_binary_frame(data)

    case :gen_tcp.send(conn.socket, frame) do
      :ok -> {:ok, conn}
      {:error, reason} -> {:error, reason}
    end
  end

  @doc """
  Receive a message from the WebSocket connection.
  Returns {:ok, frames, conn} where frames is a list of {type, data} tuples.
  """
  def receive_message(conn, timeout \\ 5000) do
    case :gen_tcp.recv(conn.socket, 0, timeout) do
      {:ok, data} ->
        frames = decode_frames(data)
        {:ok, frames, conn}

      {:error, reason} ->
        {:error, reason}
    end
  end

  @doc """
  Close the WebSocket connection.
  """
  def close(conn) do
    # Send close frame
    close_frame = encode_close_frame()
    :gen_tcp.send(conn.socket, close_frame)
    :gen_tcp.close(conn.socket)
    :ok
  end

  # Send HTTP CONNECT request to proxy
  defp send_connect_request(socket, host, port) do
    request = "CONNECT #{host}:#{port} HTTP/1.1\r\nHost: #{host}:#{port}\r\n\r\n"
    :gen_tcp.send(socket, request)
  end

  # Receive and parse CONNECT response
  defp receive_connect_response(socket, timeout) do
    case :gen_tcp.recv(socket, 0, timeout) do
      {:ok, data} ->
        response = IO.iodata_to_binary(data)

        if String.starts_with?(response, "HTTP/1.1 200") do
          {:ok, response}
        else
          {:error, {:connect_rejected, response}}
        end

      {:error, reason} ->
        {:error, {:recv_error, reason}}
    end
  end

  # Upgrade the tunneled connection to WebSocket
  defp upgrade_to_websocket(socket, host, port, path, timeout) do
    # Generate WebSocket key
    key = :crypto.strong_rand_bytes(16) |> Base.encode64()

    # Send WebSocket upgrade request through the tunnel
    request = """
    GET #{path} HTTP/1.1\r
    Host: #{host}:#{port}\r
    Upgrade: websocket\r
    Connection: Upgrade\r
    Sec-WebSocket-Key: #{key}\r
    Sec-WebSocket-Version: 13\r
    \r
    """

    with :ok <- :gen_tcp.send(socket, request),
         {:ok, response} <- :gen_tcp.recv(socket, 0, timeout) do
      response_str = IO.iodata_to_binary(response)

      if String.contains?(response_str, "101") do
        # Parse accept key from response
        accept_key = extract_accept_key(response_str)
        expected_accept = compute_accept_key(key)

        if accept_key == expected_accept do
          {:ok,
           %{
             socket: socket,
             host: host,
             port: port,
             path: path
           }}
        else
          {:error, {:invalid_accept_key, accept_key, expected_accept}}
        end
      else
        {:error, {:upgrade_failed, response_str}}
      end
    end
  end

  defp extract_accept_key(response) do
    case Regex.run(~r/Sec-WebSocket-Accept:\s*([^\r\n]+)/i, response) do
      [_, key] -> String.trim(key)
      _ -> nil
    end
  end

  defp compute_accept_key(key) do
    guid = "258EAFA5-E914-47DA-95CA-C5AB0DC85B11"
    :crypto.hash(:sha, key <> guid) |> Base.encode64()
  end

  # WebSocket frame encoding (client must mask frames)
  defp encode_text_frame(text) do
    data = :erlang.iolist_to_binary(text)
    encode_frame(0x81, data)
  end

  defp encode_binary_frame(data) do
    data = :erlang.iolist_to_binary(data)
    encode_frame(0x82, data)
  end

  defp encode_close_frame do
    encode_frame(0x88, <<>>)
  end

  defp encode_frame(opcode, data) do
    len = byte_size(data)
    mask_key = :crypto.strong_rand_bytes(4)
    masked_data = mask_data(data, mask_key)

    length_bytes =
      cond do
        len < 126 ->
          <<len::7>>

        len < 65536 ->
          <<126::7, len::16>>

        true ->
          <<127::7, len::64>>
      end

    # Opcode byte (FIN=1, RSV=0, opcode)
    # Mask bit = 1 for client frames, then length
    <<opcode, 1::1, length_bytes::bits, mask_key::binary-size(4), masked_data::binary>>
  end

  defp mask_data(data, <<m1, m2, m3, m4>>) do
    mask_data(data, [m1, m2, m3, m4], 0, [])
  end

  defp mask_data(<<>>, _mask, _i, acc), do: :erlang.iolist_to_binary(Enum.reverse(acc))

  defp mask_data(<<byte, rest::binary>>, mask, i, acc) do
    mask_byte = Enum.at(mask, rem(i, 4))
    masked = Bitwise.bxor(byte, mask_byte)
    mask_data(rest, mask, i + 1, [masked | acc])
  end

  # WebSocket frame decoding (server frames are not masked)
  defp decode_frames(data) do
    decode_frames(data, [])
  end

  defp decode_frames(<<>>, acc), do: Enum.reverse(acc)

  defp decode_frames(<<_fin::1, _rsv::3, opcode::4, 0::1, len::7, rest::binary>>, acc)
       when len < 126 do
    <<payload::binary-size(len), remaining::binary>> = rest
    frame = decode_opcode(opcode, payload)
    decode_frames(remaining, [frame | acc])
  end

  defp decode_frames(<<_fin::1, _rsv::3, opcode::4, 0::1, 126::7, len::16, rest::binary>>, acc) do
    <<payload::binary-size(len), remaining::binary>> = rest
    frame = decode_opcode(opcode, payload)
    decode_frames(remaining, [frame | acc])
  end

  defp decode_frames(<<_fin::1, _rsv::3, opcode::4, 0::1, 127::7, len::64, rest::binary>>, acc) do
    <<payload::binary-size(len), remaining::binary>> = rest
    frame = decode_opcode(opcode, payload)
    decode_frames(remaining, [frame | acc])
  end

  defp decode_frames(_data, acc) do
    # Incomplete frame or parse error, return what we have
    Enum.reverse(acc)
  end

  defp decode_opcode(0x1, data), do: {:text, data}
  defp decode_opcode(0x2, data), do: {:binary, data}
  defp decode_opcode(0x8, data), do: {:close, data}
  defp decode_opcode(0x9, data), do: {:ping, data}
  defp decode_opcode(0xA, data), do: {:pong, data}
  defp decode_opcode(op, data), do: {:unknown, op, data}
end
