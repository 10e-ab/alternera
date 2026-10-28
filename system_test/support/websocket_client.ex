# Test files `Code.require_file` this helper directly, often before the
# bootstrap has loaded the identity modules it calls into. Requiring them
# here keeps the compile order independent of the caller (require_file is
# idempotent, so the bootstrap's own require of the same path is a no-op).
Code.require_file(Path.join(__DIR__, "test_identity.ex"))

defmodule AlterneraProxy.SystemTest.WebSocketClient do
  @moduledoc """
  Simple WebSocket client helper for system tests.
  Handles WebSocket connections through the HTTP proxy using raw socket and manual frame encoding.
  """

  alias AlterneraProxy.SystemTest.TestIdentity

  # Environment variable support for remote testing
  @proxy_host System.get_env("PROXY_HOST", "127.0.0.1")
  @proxy_port String.to_integer(System.get_env("PROXY_PORT", "8888"))
  @default_timeout 10_000

  # Identity-aware socket opts (feature 027): source bind in ip mode,
  # no bind in basic mode (proxy-authorization is injected instead).
  defp proxy_tcp_opts(nil), do: [:binary, active: false]
  defp proxy_tcp_opts(client_ip), do: [:binary, active: false, ip: client_ip]

  @doc """
  Connect to a WebSocket server through the proxy.

  ## Options
    - `:host` - Target WebSocket host (required)
    - `:port` - Target WebSocket port (required)
    - `:path` - WebSocket path (default: "/")
    - `:client_ip` - Source IP for proxy auth (default: TestIdentity.client_ip/1 —
      {127, 0, 0, 3} in ip mode, no bind in basic mode)
    - `:timeout` - Connection timeout in ms (default: 10000)

  ## Returns
    - `{:ok, conn}` - WebSocket connection map
    - `{:error, reason}`
  """
  def connect(opts) do
    host = Keyword.fetch!(opts, :host)
    port = Keyword.fetch!(opts, :port)
    path = Keyword.get(opts, :path, "/")
    client_ip = Keyword.get(opts, :client_ip, TestIdentity.client_ip(:primary))
    timeout = Keyword.get(opts, :timeout, @default_timeout)
    extra_headers = Keyword.get(opts, :headers, [])

    # First establish TCP connection to proxy
    tcp_opts = proxy_tcp_opts(client_ip)

    with {:ok, socket} <- :gen_tcp.connect(~c"#{@proxy_host}", @proxy_port, tcp_opts, timeout),
         :ok <- send_connect_request(socket, host, port),
         {:ok, _response} <- receive_connect_response(socket, timeout),
         {:ok, conn} <- upgrade_to_websocket(socket, host, port, path, timeout, extra_headers) do
      {:ok, conn}
    else
      {:error, reason} -> {:error, reason}
    end
  end

  @doc """
  Send a text message over the WebSocket connection.
  """
  def send_text(conn, message) do
    frame =
      if Map.get(conn, :compressed) do
        encode_compressed_text_frame(message, conn.deflate)
      else
        encode_text_frame(message)
      end

    case :gen_tcp.send(conn.socket, frame) do
      :ok -> {:ok, conn}
      {:error, reason} -> {:error, reason}
    end
  end

  @doc """
  Send a binary message over the WebSocket connection.
  """
  def send_binary(conn, data) do
    frame =
      if Map.get(conn, :compressed) do
        encode_compressed_binary_frame(data, conn.deflate)
      else
        encode_binary_frame(data)
      end

    case :gen_tcp.send(conn.socket, frame) do
      :ok -> {:ok, conn}
      {:error, reason} -> {:error, reason}
    end
  end

  @doc """
  Receive a message from the WebSocket connection.
  Returns {:ok, frames, conn} where frames is a list of {type, data} tuples.

  This function handles WebSocket fragmentation by accumulating fragments
  until a complete message is received (FIN=1).
  """
  def receive_message(conn, timeout \\ 5000) do
    # Get any existing fragment buffer from the connection
    fragment = Map.get(conn, :fragment, nil)
    buffer = Map.get(conn, :buffer, <<>>)
    inflate = Map.get(conn, :inflate)

    receive_message_loop(conn, fragment, buffer, [], timeout, inflate)
  end

  # Loop to receive and accumulate fragments until we have complete messages
  defp receive_message_loop(conn, fragment, buffer, complete_frames, timeout, inflate) do
    case :gen_tcp.recv(conn.socket, 0, timeout) do
      {:ok, data} ->
        combined = buffer <> data

        {frames, fragment, remaining, inflate} =
          decode_frames_with_fragmentation(combined, fragment, [], inflate)

        # Add any complete frames to our accumulator
        new_complete = complete_frames ++ frames

        # If we have complete frames, return them
        if new_complete != [] do
          # Update connection with fragment state for next call
          updated_conn =
            conn
            |> Map.put(:fragment, fragment)
            |> Map.put(:buffer, remaining)
            |> Map.put(:inflate, inflate)

          {:ok, new_complete, updated_conn}
        else
          # No complete frames yet, keep receiving
          receive_message_loop(conn, fragment, remaining, [], timeout, inflate)
        end

      {:error, reason} ->
        {:error, reason}
    end
  end

  @doc """
  Send a ping frame over the WebSocket connection.
  """
  def send_ping(conn, data \\ <<>>) do
    frame = encode_ping_frame(data)

    case :gen_tcp.send(conn.socket, frame) do
      :ok -> {:ok, conn}
      {:error, reason} -> {:error, reason}
    end
  end

  @doc """
  Send a pong frame over the WebSocket connection.
  """
  def send_pong(conn, data \\ <<>>) do
    frame = encode_pong_frame(data)

    case :gen_tcp.send(conn.socket, frame) do
      :ok -> {:ok, conn}
      {:error, reason} -> {:error, reason}
    end
  end

  @doc """
  Close the WebSocket connection with optional close code and reason.
  """
  def close(conn, code \\ nil, reason \\ nil) do
    # Send close frame
    close_frame = encode_close_frame(code, reason)
    :gen_tcp.send(conn.socket, close_frame)

    # Release zlib contexts before closing the socket to avoid port leaks
    if Map.get(conn, :compressed) do
      :zlib.close(conn.inflate)
      :zlib.close(conn.deflate)
    end

    :gen_tcp.close(conn.socket)
    :ok
  end

  @doc """
  Connect to a WebSocket server through the proxy in forward-mode (no CONNECT tunnel).
  The proxy processes the WebSocket upgrade directly, enabling permessage-deflate
  compression negotiation through the proxy's WebSocket handler.

  Same options as connect/1.
  """
  def connect_forward(opts) do
    host = Keyword.fetch!(opts, :host)
    port = Keyword.fetch!(opts, :port)
    path = Keyword.get(opts, :path, "/")
    client_ip = Keyword.get(opts, :client_ip, TestIdentity.client_ip(:primary))
    timeout = Keyword.get(opts, :timeout, @default_timeout)

    # Forward-mode upgrades hit the proxy directly, so the default
    # proxy-authorization (basic mode) rides the upgrade request headers.
    # Callers that set their own proxy-authorization keep theirs.
    extra_headers =
      opts
      |> Keyword.get(:headers, [])
      |> maybe_add_default_proxy_auth()

    # Connect to proxy directly (no CONNECT tunnel)
    tcp_opts = proxy_tcp_opts(client_ip)

    with {:ok, socket} <- :gen_tcp.connect(~c"#{@proxy_host}", @proxy_port, tcp_opts, timeout),
         {:ok, conn} <-
           upgrade_to_websocket_forward(socket, host, port, path, timeout, extra_headers) do
      # If compression was negotiated, set up inflate/deflate contexts
      extensions = Map.get(conn.response_headers, "sec-websocket-extensions", "")

      conn =
        if extensions =~ "permessage-deflate" do
          inflate = :zlib.open()
          :ok = :zlib.inflateInit(inflate, -15)
          deflate = :zlib.open()
          :ok = :zlib.deflateInit(deflate, :best_compression, :deflated, -15, 8, :default)
          Map.merge(conn, %{inflate: inflate, deflate: deflate, compressed: true})
        else
          conn
        end

      {:ok, conn}
    else
      {:error, reason} -> {:error, reason}
    end
  end

  # Upgrade via forward-mode: sends GET with absolute URI to the proxy
  defp upgrade_to_websocket_forward(socket, host, port, path, timeout, extra_headers) do
    key = :crypto.strong_rand_bytes(16) |> Base.encode64()

    extra_lines = Enum.map_join(extra_headers, "", fn {k, v} -> "#{k}: #{v}\r\n" end)

    # Forward-mode: absolute URI in the request line
    request =
      "GET http://#{host}:#{port}#{path} HTTP/1.1\r\n" <>
        "Host: #{host}:#{port}\r\n" <>
        "Upgrade: websocket\r\n" <>
        "Connection: Upgrade\r\n" <>
        "Sec-WebSocket-Key: #{key}\r\n" <>
        "Sec-WebSocket-Version: 13\r\n" <>
        extra_lines <>
        "\r\n"

    with :ok <- :gen_tcp.send(socket, request),
         {:ok, response} <- :gen_tcp.recv(socket, 0, timeout) do
      response_str = IO.iodata_to_binary(response)

      if String.contains?(response_str, "101") do
        accept_key = extract_accept_key(response_str)
        expected_accept = compute_accept_key(key)

        if accept_key == expected_accept do
          response_headers = parse_response_headers(response_str)

          {:ok,
           %{
             socket: socket,
             host: host,
             port: port,
             path: path,
             response_headers: response_headers
           }}
        else
          {:error, {:invalid_accept_key, accept_key, expected_accept}}
        end
      else
        {:error, {:upgrade_failed, response_str}}
      end
    end
  end

  # Send HTTP CONNECT request to proxy (with the default proxy-authorization
  # line in basic identity mode; empty string in ip mode)
  defp send_connect_request(socket, host, port) do
    request =
      "CONNECT #{host}:#{port} HTTP/1.1\r\nHost: #{host}:#{port}\r\n" <>
        TestIdentity.proxy_auth_line(:primary) <> "\r\n"

    :gen_tcp.send(socket, request)
  end

  # Inject the identity-mode default proxy-authorization header unless the
  # caller supplied one (case-insensitive lookup; nil auth means ip mode).
  defp maybe_add_default_proxy_auth(headers) do
    has_proxy_auth? =
      Enum.any?(headers, fn {k, _v} -> String.downcase(to_string(k)) == "proxy-authorization" end)

    case {has_proxy_auth?, TestIdentity.auth_header(:primary)} do
      {false, auth} when is_binary(auth) -> [{"proxy-authorization", auth} | headers]
      _ -> headers
    end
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
  defp upgrade_to_websocket(socket, host, port, path, timeout, extra_headers) do
    # Generate WebSocket key
    key = :crypto.strong_rand_bytes(16) |> Base.encode64()

    extra_lines = Enum.map_join(extra_headers, "", fn {k, v} -> "#{k}: #{v}\r\n" end)

    request =
      "GET #{path} HTTP/1.1\r\n" <>
        "Host: #{host}:#{port}\r\n" <>
        "Upgrade: websocket\r\n" <>
        "Connection: Upgrade\r\n" <>
        "Sec-WebSocket-Key: #{key}\r\n" <>
        "Sec-WebSocket-Version: 13\r\n" <>
        extra_lines <>
        "\r\n"

    with :ok <- :gen_tcp.send(socket, request),
         {:ok, response} <- :gen_tcp.recv(socket, 0, timeout) do
      response_str = IO.iodata_to_binary(response)

      if String.contains?(response_str, "101") do
        accept_key = extract_accept_key(response_str)
        expected_accept = compute_accept_key(key)

        if accept_key == expected_accept do
          response_headers = parse_response_headers(response_str)

          {:ok,
           %{
             socket: socket,
             host: host,
             port: port,
             path: path,
             response_headers: response_headers
           }}
        else
          {:error, {:invalid_accept_key, accept_key, expected_accept}}
        end
      else
        {:error, {:upgrade_failed, response_str}}
      end
    end
  end

  defp parse_response_headers(response_str) do
    response_str
    |> String.split("\r\n")
    |> Enum.drop(1)
    |> Enum.take_while(&(&1 != ""))
    |> Enum.map(fn line ->
      case String.split(line, ": ", parts: 2) do
        [key, value] -> {String.downcase(key), value}
        _ -> nil
      end
    end)
    |> Enum.reject(&is_nil/1)
    |> Enum.group_by(fn {k, _} -> k end, fn {_, v} -> v end)
    |> Map.new(fn {k, vs} -> {k, Enum.join(vs, ", ")} end)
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

  # Compressed frame encoding (RSV1=1, opcode text=0x1 → 0xC1, binary=0x2 → 0xC2)
  defp encode_compressed_text_frame(text, deflate) do
    data = :erlang.iolist_to_binary(text)
    compressed = deflate_data(deflate, data)
    encode_frame(0xC1, compressed)
  end

  defp encode_compressed_binary_frame(data, deflate) do
    data = :erlang.iolist_to_binary(data)
    compressed = deflate_data(deflate, data)
    encode_frame(0xC2, compressed)
  end

  defp deflate_data(deflate, data) do
    deflated = deflate |> :zlib.deflate(data, :sync) |> IO.iodata_to_binary()
    # Remove trailing 0x00 0x00 0xFF 0xFF per RFC 7692.
    # Guard against negative size in case the deflated output is unexpectedly short.
    data_size = byte_size(deflated) - 4

    if data_size >= 0 do
      case deflated do
        <<trimmed::binary-size(^data_size), 0x00, 0x00, 0xFF, 0xFF>> -> trimmed
        other -> other
      end
    else
      deflated
    end
  end

  defp encode_ping_frame(data) do
    encode_frame(0x89, data)
  end

  defp encode_pong_frame(data) do
    encode_frame(0x8A, data)
  end

  defp encode_close_frame(nil, nil) do
    encode_frame(0x88, <<>>)
  end

  defp encode_close_frame(code, nil) when is_integer(code) do
    encode_frame(0x88, <<code::16>>)
  end

  defp encode_close_frame(code, reason) when is_integer(code) and is_binary(reason) do
    encode_frame(0x88, <<code::16, reason::binary>>)
  end

  defp encode_close_frame(_, _) do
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

        len < 65_536 ->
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

  # WebSocket frame decoding with fragmentation support
  # Returns {complete_frames, fragment_state, remaining_data}
  # - complete_frames: List of complete {type, data} tuples
  # - fragment_state: Current fragment being assembled, or nil
  # - remaining_data: Incomplete frame data to buffer for next recv

  defp decode_frames_with_fragmentation(<<>>, fragment, acc, inflate) do
    {Enum.reverse(acc), fragment, <<>>, inflate}
  end

  # Small payload (< 126 bytes)
  defp decode_frames_with_fragmentation(
         <<fin::1, rsv1::1, _rsv2_3::2, opcode::4, 0::1, len::7, rest::binary>>,
         fragment,
         acc,
         inflate
       )
       when len < 126 and byte_size(rest) >= len do
    <<payload::binary-size(^len), remaining::binary>> = rest
    {payload, inflate} = maybe_inflate(payload, rsv1, inflate)
    {new_acc, new_fragment} = process_frame(fin, opcode, payload, fragment, acc)
    decode_frames_with_fragmentation(remaining, new_fragment, new_acc, inflate)
  end

  # Medium payload (126-65535 bytes)
  defp decode_frames_with_fragmentation(
         <<fin::1, rsv1::1, _rsv2_3::2, opcode::4, 0::1, 126::7, len::16, rest::binary>>,
         fragment,
         acc,
         inflate
       )
       when byte_size(rest) >= len do
    <<payload::binary-size(^len), remaining::binary>> = rest
    {payload, inflate} = maybe_inflate(payload, rsv1, inflate)
    {new_acc, new_fragment} = process_frame(fin, opcode, payload, fragment, acc)
    decode_frames_with_fragmentation(remaining, new_fragment, new_acc, inflate)
  end

  # Large payload (> 65535 bytes)
  defp decode_frames_with_fragmentation(
         <<fin::1, rsv1::1, _rsv2_3::2, opcode::4, 0::1, 127::7, len::64, rest::binary>>,
         fragment,
         acc,
         inflate
       )
       when byte_size(rest) >= len do
    <<payload::binary-size(^len), remaining::binary>> = rest
    {payload, inflate} = maybe_inflate(payload, rsv1, inflate)
    {new_acc, new_fragment} = process_frame(fin, opcode, payload, fragment, acc)
    decode_frames_with_fragmentation(remaining, new_fragment, new_acc, inflate)
  end

  # Incomplete frame - not enough data yet, return remaining for buffering
  defp decode_frames_with_fragmentation(data, fragment, acc, inflate) do
    {Enum.reverse(acc), fragment, data, inflate}
  end

  # Decompress payload if RSV1 is set (permessage-deflate) and inflate context exists
  defp maybe_inflate(payload, 1, inflate) when inflate != nil do
    data =
      inflate
      |> :zlib.inflate(<<payload::binary, 0x00, 0x00, 0xFF, 0xFF>>)
      |> IO.iodata_to_binary()

    {data, inflate}
  end

  defp maybe_inflate(payload, _rsv1, inflate), do: {payload, inflate}

  # Process a decoded frame, handling fragmentation
  # fin=1 means this is the final frame of a message
  # opcode=0 means this is a continuation frame

  # Final frame, no ongoing fragment - complete message
  defp process_frame(1, opcode, payload, nil, acc) when opcode != 0 do
    frame = decode_opcode(opcode, payload)
    {[frame | acc], nil}
  end

  # Final frame, has ongoing fragment - complete the fragmented message
  defp process_frame(1, 0, payload, {type, data}, acc) do
    complete_payload = data <> payload
    frame = {type, complete_payload}
    {[frame | acc], nil}
  end

  # Non-final frame, no ongoing fragment - start new fragment
  defp process_frame(0, opcode, payload, nil, acc) when opcode != 0 do
    type =
      case opcode do
        0x1 -> :text
        0x2 -> :binary
        _ -> :unknown
      end

    {acc, {type, payload}}
  end

  # Non-final frame, has ongoing fragment - append to fragment (continuation)
  defp process_frame(0, 0, payload, {type, data}, acc) do
    {acc, {type, data <> payload}}
  end

  # Control frames (ping, pong, close) are never fragmented
  # They can appear between data frame fragments
  defp process_frame(1, opcode, payload, fragment, acc) when opcode >= 8 do
    frame = decode_opcode(opcode, payload)
    {[frame | acc], fragment}
  end

  # Fallback - unexpected state
  defp process_frame(_fin, _opcode, _payload, fragment, acc) do
    {acc, fragment}
  end

  defp decode_opcode(0x1, data), do: {:text, data}
  defp decode_opcode(0x2, data), do: {:binary, data}
  defp decode_opcode(0x8, data), do: {:close, data}
  defp decode_opcode(0x9, data), do: {:ping, data}
  defp decode_opcode(0xA, data), do: {:pong, data}
  defp decode_opcode(op, data), do: {:unknown, op, data}
end
