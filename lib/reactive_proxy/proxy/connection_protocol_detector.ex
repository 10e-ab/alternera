defmodule ReactiveProxy.Proxy.ConnectionProtocolDetector do
  @moduledoc """
  Detects the protocol being used by a client connection by examining the first bytes.
  Supports HTTP/1.1, HTTP/2 cleartext (h2c with prior knowledge), and TLS connections.

  This is different from ProtocolDetector which examines HTTP headers.
  This module examines the raw bytes to determine the wire protocol.
  """

  require Logger

  alias ReactiveProxy.Proxy.Streaming.H2PrefaceDetector

  # HTTP/2 connection preface that clients send with prior knowledge
  @http2_preface "PRI * HTTP/2.0\r\n\r\nSM\r\n\r\n"
  @http2_preface_length byte_size(@http2_preface)

  # TLS record header starts with content type 0x16 (handshake)
  @tls_handshake_byte 0x16

  @doc """
  Detects the protocol from a socket by reading and examining the first bytes.

  Since Elixir's :gen_tcp doesn't support MSG_PEEK, we read the bytes and
  return them along with the detected protocol so the caller can handle them.

  Returns:
    - {:ok, :http2_cleartext, preface_data} - HTTP/2 with prior knowledge (h2c)
    - {:ok, :tls, first_bytes} - TLS connection (could negotiate HTTP/2 via ALPN)
    - {:ok, :http1, first_bytes} - Plain HTTP/1.1
    - {:error, reason} - Detection failed
  """
  def detect_protocol(socket, connection_id) do
    # Ensure socket is in raw mode for reading
    case :inet.setopts(socket, packet: :raw, active: false, mode: :binary) do
      :ok ->
        # Read enough bytes to detect the protocol
        # We need at least 5 bytes for TLS or the HTTP/2 preface start
        case :gen_tcp.recv(socket, 0, 1000) do
          {:ok, data} when byte_size(data) > 0 ->
            finish_detection(socket, data, connection_id)

          {:error, :timeout} ->
            Logger.warning("[Conn #{connection_id}] Timeout waiting for initial data")
            {:error, :timeout}

          {:error, reason} ->
            Logger.warning(
              "[Conn #{connection_id}] Failed to read from socket: #{inspect(reason)}"
            )

            {:error, reason}
        end

      {:error, reason} ->
        Logger.error("[Conn #{connection_id}] Failed to set socket options: #{inspect(reason)}")
        {:error, reason}
    end
  end

  # `identify_protocol/1` can return `:need_more_bytes` when the data so far
  # is a true prefix of the H2 preface or of a TLS record header — keep
  # reading until a real classification lands. Bounded: the preface decides
  # definitively once 24 bytes are in and any divergence is `:preface_absent`
  # immediately, and a TLS record header is settled by byte 3.
  defp finish_detection(socket, data, connection_id) do
    case identify_protocol(data) do
      :need_more_bytes ->
        case :gen_tcp.recv(socket, 0, 1000) do
          {:ok, more} ->
            finish_detection(socket, data <> more, connection_id)

          {:error, reason} ->
            Logger.warning(
              "[Conn #{connection_id}] Connection ended mid-preface after " <>
                "#{byte_size(data)} byte(s): #{inspect(reason)}"
            )

            {:error, reason}
        end

      protocol ->
        Logger.debug(
          "[Conn #{connection_id}] Detected protocol: #{inspect(protocol)} from first bytes: #{inspect(binary_part(data, 0, min(10, byte_size(data))))}"
        )

        {:ok, protocol, data}
    end
  end

  @doc """
  Identifies the protocol from the data bytes.

  Returns `:http2_cleartext`, `:tls`, `:http1`, or `:need_more_bytes` when
  the bytes so far are a true prefix of the HTTP/2 connection preface or of
  a TLS handshake record header — callers holding the socket must read more
  bytes before deciding (`detect_protocol/2` does this internally).
  """
  def identify_protocol(data) when is_binary(data) do
    case H2PrefaceDetector.detect(data) do
      :preface_present ->
        :http2_cleartext

      :need_more_bytes ->
        :need_more_bytes

      :preface_absent ->
        cond do
          # Check for TLS handshake
          tls_handshake?(data) ->
            :tls

          # A ClientHello whose first TCP segment carried only 1-2 bytes is
          # not yet distinguishable from a plain request; falling through to
          # the :http1 default here answers the handshake with a plaintext
          # 400, which the client reports as an unsupported_record_type alert.
          tls_handshake_prefix?(data) ->
            :need_more_bytes

          # Check for HTTP/1.x methods
          http1_request?(data) ->
            :http1

          # Default to HTTP/1.1 if we can't determine. A fragmented method
          # ("GE") lands here and is already classified correctly, so we do
          # not spend the detector's 1s read budget on it — the H1 path
          # completes a fragmented head under the longer inbound timeout.
          true ->
            :http1
        end
    end
  end

  # Check if data starts with TLS handshake
  defp tls_handshake?(<<@tls_handshake_byte, 0x03, _minor, _rest::binary>>) do
    # 0x03 is the major version for all TLS versions (1.0-1.3)
    true
  end

  defp tls_handshake?(_), do: false

  # A strict prefix of a handshake record header: the major version must be
  # 0x03 for every TLS version, so <<0x16, 0x04>> has already diverged and is
  # not a prefix.
  defp tls_handshake_prefix?(<<@tls_handshake_byte>>), do: true
  defp tls_handshake_prefix?(<<@tls_handshake_byte, 0x03>>), do: true
  defp tls_handshake_prefix?(_), do: false

  # Check if data starts with an HTTP method
  defp http1_request?(data) do
    # Check if it starts with a valid HTTP method
    http_methods = [
      "GET ",
      "POST ",
      "PUT ",
      "DELETE ",
      "HEAD ",
      "OPTIONS ",
      "PATCH ",
      "CONNECT ",
      "TRACE "
    ]

    Enum.any?(http_methods, fn method ->
      String.starts_with?(data, method)
    end)
  end

  @doc """
  Validates and consumes the complete HTTP/2 preface.
  The initial data buffer should contain at least the start of the preface.

  `transport` is `:gen_tcp` (default) or `:ssl` — the preface also arrives
  decrypted on the secure ingress's TLS leg (feature 029), where the socket
  is an `:sslsocket` and only the top-up read differs.

  Returns:
    - {:ok, remaining_data} - Preface valid, returns any extra data after preface
    - {:error, :invalid_preface} - Not a valid HTTP/2 preface
  """
  def validate_http2_preface(socket, initial_data, transport \\ :gen_tcp) do
    if String.starts_with?(initial_data, @http2_preface) do
      # We have at least the start of the preface
      if byte_size(initial_data) >= @http2_preface_length do
        # We have the full preface (or more)
        case binary_part(initial_data, 0, @http2_preface_length) do
          @http2_preface ->
            remaining =
              binary_part(
                initial_data,
                @http2_preface_length,
                byte_size(initial_data) - @http2_preface_length
              )

            {:ok, remaining}

          _ ->
            {:error, :invalid_preface}
        end
      else
        # Need to read more to get the full preface
        bytes_needed = @http2_preface_length - byte_size(initial_data)

        case preface_recv(socket, transport, bytes_needed) do
          {:ok, more_data} ->
            full_preface = initial_data <> more_data

            if full_preface == @http2_preface do
              {:ok, <<>>}
            else
              {:error, :invalid_preface}
            end

          error ->
            error
        end
      end
    else
      {:error, :invalid_preface}
    end
  end

  defp preface_recv(socket, :gen_tcp, bytes_needed),
    do: :gen_tcp.recv(socket, bytes_needed, 5000)

  defp preface_recv(socket, :ssl, bytes_needed),
    do: :ssl.recv(socket, bytes_needed, 5000)

  @doc """
  Checks if the given binary data looks like an HTTP/2 frame.
  HTTP/2 frames start with a 9-byte header.
  """
  def looks_like_http2_frame?(<<_length::24, _type::8, _flags::8, _stream_id::32, _rest::binary>>) do
    true
  end

  def looks_like_http2_frame?(_), do: false
end
