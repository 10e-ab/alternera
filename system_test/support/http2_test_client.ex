defmodule ReactiveProxy.SystemTest.Http2TestClient do
  @moduledoc """
  Low-level HTTP/2 test client for system tests that need raw frame control.

  Uses raw TCP + HPAX for HPACK encoding. Supports:
  - h2c upgrade from HTTP/1.1
  - HTTP/2 prior knowledge (direct h2c)
  - Sending/receiving individual frames
  - HEADERS, DATA, RST_STREAM, SETTINGS, PRIORITY, CONTINUATION

  ## Usage

      # h2c upgrade through proxy
      {:ok, client} = Http2TestClient.connect_h2c_upgrade(host, port, path)

      # Send request and get response
      {:ok, client, response} = Http2TestClient.request(client, :get, "/test")

      # Close
      Http2TestClient.close(client)
  """

  require Logger
  import Bitwise

  # Frame types (RFC 7540 Section 6)
  @data 0x0
  @headers 0x1
  @priority 0x2
  @rst_stream 0x3
  @settings 0x4
  @goaway 0x7
  @window_update 0x8
  @continuation 0x9

  # Flags
  @flag_end_stream 0x1
  @flag_end_headers 0x4
  @flag_ack 0x1
  @flag_padded 0x8
  @flag_priority 0x20

  # HTTP/2 connection preface
  @connection_preface "PRI * HTTP/2.0\r\n\r\nSM\r\n\r\n"

  defstruct [:socket, :hpack_encode, :hpack_decode, :next_stream_id, :settings]

  @doc """
  Connect to the proxy, perform h2c upgrade, and establish HTTP/2 session.
  Returns a client struct ready for making requests.
  """
  def connect_h2c_upgrade(proxy_host, proxy_port, target_url, opts \\ []) do
    client_ip = Keyword.get(opts, :client_ip, {127, 0, 0, 3})

    with {:ok, socket} <- :gen_tcp.connect(
           charlist(proxy_host), proxy_port,
           [:binary, active: false, ip: client_ip, packet: :raw]
         ),
         :ok <- send_h2c_upgrade(socket, target_url),
         {:ok, _response} <- read_101_response(socket),
         {:ok, client} <- do_h2_handshake(socket) do
      # After h2c upgrade, the initial request becomes stream 1 (RFC 7540 §3.2).
      # Read the response for stream 1, then set next_stream_id to 3.
      case read_response(client, 1) do
        {:ok, client, initial_response} ->
          client = %{client | next_stream_id: 3}
          {:ok, client, initial_response}

        {:error, reason} ->
          {:error, {:initial_response_failed, reason}}
      end
    end
  end

  @doc """
  Connect directly with HTTP/2 prior knowledge (no upgrade).
  """
  def connect_h2c_direct(proxy_host, proxy_port, opts \\ []) do
    client_ip = Keyword.get(opts, :client_ip, {127, 0, 0, 3})

    with {:ok, socket} <-
           :gen_tcp.connect(
             charlist(proxy_host),
             proxy_port,
             [:binary, active: false, ip: client_ip, packet: :raw]
           ) do
      # Don't send the preface here — `do_h2_handshake/1` sends preface
      # + initial SETTINGS in one frame. Sending it twice corrupts the
      # H2 stream and the proxy closes the connection.
      do_h2_handshake(socket)
    end
  end

  @doc """
  Send an HTTP/2 request and receive the response.
  """
  def request(client, method, url, headers \\ [], body \\ nil) do
    uri = URI.parse(url)
    stream_id = client.next_stream_id

    # Build pseudo-headers + regular headers with HPAX :store action
    request_headers =
      [
        {:store, ":method", String.upcase(to_string(method))},
        {:store, ":path", uri.path || "/"},
        {:store, ":scheme", "http"},
        {:store, ":authority", "#{uri.host}:#{uri.port}"}
      ] ++ Enum.map(headers, fn {k, v} -> {:store, k, v} end)

    # HPACK encode
    {encoded, new_encode_table} = HPAX.encode(request_headers, client.hpack_encode)
    client = %{client | hpack_encode: new_encode_table}

    # Determine flags
    flags = @flag_end_headers
    flags = if body == nil, do: flags ||| @flag_end_stream, else: flags

    # Send HEADERS frame
    :ok = send_frame(client.socket, @headers, flags, stream_id, IO.iodata_to_binary(encoded))

    # Send DATA frame if body present
    if body do
      :ok = send_frame(client.socket, @data, @flag_end_stream, stream_id, body)
    end

    client = %{client | next_stream_id: stream_id + 2}

    # Read response
    case read_response(client, stream_id) do
      {:ok, client, response} -> {:ok, client, response}
      {:error, reason} -> {:error, reason}
    end
  end

  @doc """
  Send a RST_STREAM frame for a specific stream.
  """
  def send_rst_stream(client, stream_id, error_code \\ 0x0) do
    payload = <<error_code::32>>
    :ok = send_frame(client.socket, @rst_stream, 0, stream_id, payload)
    {:ok, client}
  end

  @doc """
  Send HEADERS split across HEADERS + CONTINUATION frames.
  """
  def send_headers_with_continuation(client, method, url, extra_headers \\ []) do
    uri = URI.parse(url)
    stream_id = client.next_stream_id

    request_headers =
      [
        {:store, ":method", String.upcase(to_string(method))},
        {:store, ":path", uri.path || "/"},
        {:store, ":scheme", "http"},
        {:store, ":authority", "#{uri.host}:#{uri.port}"}
      ] ++ Enum.map(extra_headers, fn {k, v} -> {:store, k, v} end)

    {encoded, new_encode_table} = HPAX.encode(request_headers, client.hpack_encode)
    client = %{client | hpack_encode: new_encode_table}

    encoded_bin = IO.iodata_to_binary(encoded)

    # Split encoded headers: first part in HEADERS, rest in CONTINUATION
    split_at = div(byte_size(encoded_bin), 2)
    <<first_part::binary-size(split_at), second_part::binary>> = encoded_bin

    # HEADERS without END_HEADERS (will be continued)
    :ok = send_frame(client.socket, @headers, @flag_end_stream, stream_id, first_part)

    # CONTINUATION with END_HEADERS
    :ok = send_frame(client.socket, @continuation, @flag_end_headers, stream_id, second_part)

    client = %{client | next_stream_id: stream_id + 2}

    case read_response(client, stream_id) do
      {:ok, client, response} -> {:ok, client, response}
      {:error, reason} -> {:error, reason}
    end
  end

  @doc """
  Send a PRIORITY frame.
  """
  def send_priority(client, stream_id, dependency \\ 0, weight \\ 16, exclusive \\ false) do
    e_bit = if exclusive, do: 1, else: 0
    payload = <<e_bit::1, dependency::31, weight - 1::8>>
    :ok = send_frame(client.socket, @priority, 0, stream_id, payload)
    {:ok, client}
  end

  @doc """
  Close the connection.
  """
  def close(client) do
    :gen_tcp.close(client.socket)
    :ok
  end

  # --- Private ---

  defp send_h2c_upgrade(socket, target_url) do
    uri = URI.parse(target_url)
    settings_payload = Base.url_encode64(<<>>, padding: false)

    request =
      "GET #{target_url} HTTP/1.1\r\n" <>
        "Host: #{uri.host}:#{uri.port}\r\n" <>
        "Connection: Upgrade, HTTP2-Settings\r\n" <>
        "Upgrade: h2c\r\n" <>
        "HTTP2-Settings: #{settings_payload}\r\n" <>
        "\r\n"

    :gen_tcp.send(socket, request)
  end

  defp read_101_response(socket) do
    case :gen_tcp.recv(socket, 0, 5000) do
      {:ok, data} ->
        if String.contains?(data, "HTTP/1.1 101") do
          {:ok, data}
        else
          {:error, {:upgrade_rejected, data}}
        end

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp do_h2_handshake(socket) do
    hpack_encode = HPAX.new(4096)
    hpack_decode = HPAX.new(4096)

    # Send client connection preface + empty SETTINGS. We do NOT block
    # waiting for server SETTINGS here: the streaming H2 path
    # (`Http2Handler.attempt_byte_faithful`) buffers inbound bytes until
    # it sees the first HEADERS frame before doing anything else,
    # including sending its own SETTINGS. A strict client that waits for
    # server SETTINGS before sending HEADERS deadlocks. Mint avoids this
    # by pipelining HEADERS immediately; we mirror that behavior — the
    # caller's `request/5` call sends HEADERS, the server responds with
    # SETTINGS + the request's HEADERS/RST, and `read_response_loop/3`
    # drains the SETTINGS as a setup frame.
    case :gen_tcp.send(socket, @connection_preface <> <<0::24, @settings::8, 0::8, 0::1, 0::31>>) do
      :ok ->
        {:ok,
         %__MODULE__{
           socket: socket,
           hpack_encode: hpack_encode,
           hpack_decode: hpack_decode,
           next_stream_id: 1,
           settings: %{}
         }}

      {:error, reason} ->
        :gen_tcp.close(socket)
        {:error, {:handshake_failed, reason}}
    end
  end

  defp handshake_loop(_socket, 0), do: :ok

  defp handshake_loop(socket, remaining) do
    case read_frame(socket, 2000) do
      {:ok, %{type: @settings, flags: flags}} ->
        if band(flags, @flag_ack) == 0 do
          # Server SETTINGS — ACK it
          send_frame(socket, @settings, @flag_ack, 0, <<>>)
          handshake_loop(socket, remaining - 1)
        else
          # Server ACK'd our SETTINGS — done
          :ok
        end

      {:ok, %{type: @window_update}} ->
        handshake_loop(socket, remaining - 1)

      {:ok, _frame} ->
        handshake_loop(socket, remaining - 1)

      {:error, :timeout} ->
        {:error, :handshake_timeout}

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp read_response(client, stream_id) do
    read_response_loop(client, stream_id, %{status: nil, headers: [], body: <<>>, trailers: []})
  end

  defp read_response_loop(client, stream_id, response) do
    case read_frame(client.socket, 10_000) do
      {:ok, %{type: @headers, stream_id: ^stream_id, flags: flags, payload: payload}} ->
        handle_headers_frame(client, stream_id, response, flags, payload)

      {:ok, %{type: @data, stream_id: ^stream_id, flags: flags, payload: payload}} ->
        handle_data_frame(client, stream_id, response, flags, payload)

      {:ok, %{type: @rst_stream, stream_id: ^stream_id, payload: <<error_code::32>>}} ->
        {:error, {:rst_stream, error_code}}

      {:ok, %{type: @window_update}} ->
        read_response_loop(client, stream_id, response)

      {:ok, %{type: @settings, flags: flags}} ->
        if band(flags, @flag_ack) == 0 do
          send_frame(client.socket, @settings, @flag_ack, 0, <<>>)
        end

        read_response_loop(client, stream_id, response)

      {:ok, %{type: type}} ->
        Logger.debug("[Http2TestClient] Ignoring frame type #{type}")
        read_response_loop(client, stream_id, response)

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp handle_headers_frame(client, stream_id, response, flags, payload) do
    case HPAX.decode(payload, client.hpack_decode) do
      {:ok, headers, new_decode_table} ->
        client = %{client | hpack_decode: new_decode_table}
        response = merge_headers_into_response(response, headers)
        finish_or_continue(client, stream_id, response, flags)

      {:error, reason} ->
        {:error, {:hpack_decode_error, reason}}
    end
  end

  defp merge_headers_into_response(%{status: nil} = response, headers) do
    status =
      Enum.find_value(headers, fn
        {":status", val} -> String.to_integer(val)
        _ -> nil
      end)

    regular_headers = Enum.reject(headers, fn {k, _v} -> String.starts_with?(k, ":") end)
    %{response | status: status, headers: regular_headers}
  end

  defp merge_headers_into_response(response, headers) do
    %{response | trailers: headers}
  end

  defp handle_data_frame(client, stream_id, response, flags, payload) do
    finish_or_continue(client, stream_id, %{response | body: response.body <> payload}, flags)
  end

  defp finish_or_continue(client, stream_id, response, flags) do
    if Bitwise.band(flags, @flag_end_stream) != 0 do
      {:ok, client, response}
    else
      read_response_loop(client, stream_id, response)
    end
  end

  # --- Frame I/O ---

  defp send_frame(socket, type, flags, stream_id, payload) do
    length = byte_size(payload)
    frame = <<length::24, type::8, flags::8, 0::1, stream_id::31, payload::binary>>
    :gen_tcp.send(socket, frame)
  end

  defp read_frame(socket, timeout \\ 5000) do
    # Read 9-byte frame header
    case :gen_tcp.recv(socket, 9, timeout) do
      {:ok, <<length::24, type::8, flags::8, _::1, stream_id::31>>} ->
        # Read payload
        if length > 0 do
          case :gen_tcp.recv(socket, length, timeout) do
            {:ok, payload} ->
              {:ok, %{type: type, flags: flags, stream_id: stream_id, payload: payload}}

            {:error, reason} ->
              {:error, reason}
          end
        else
          {:ok, %{type: type, flags: flags, stream_id: stream_id, payload: <<>>}}
        end

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp charlist(str) when is_binary(str), do: String.to_charlist(str)
  defp charlist(str) when is_list(str), do: str
end
