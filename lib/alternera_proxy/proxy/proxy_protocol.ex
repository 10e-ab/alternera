defmodule AlterneraProxy.Proxy.ProxyProtocol do
  @moduledoc """
  Reads a PROXY protocol v1 header from a freshly accepted socket.

      PROXY TCP4 <source> <destination> <source port> <destination port>\\r\\n

  `read_header/1` returns the source address, which the listener then takes
  as the client's (`HttpProxyServer.resolve_client_ip/1`). The address is
  used as an ETS key, in log lines and in recorded rows, so it is returned
  only when it parses as an address of the family the line names, and in the
  form `:inet.ntoa/1` gives a socket's own peer address.

  The line is read a byte at a time, because what follows it belongs to the
  protocol detector, and is given up on at the 107 bytes the protocol allows
  a v1 line. Version 2, the binary form, is not parsed.

  Whether the header may be believed at all is not decided here: see "The
  PROXY protocol header" in `docs/internals/chapters/inbound-lifecycle.adoc`.
  """

  require Logger

  @signature "PROXY "
  # The longest v1 line, signature and CRLF included (PROXY protocol
  # specification, section 2.1).
  @max_line_bytes 107
  @max_fields_bytes @max_line_bytes - byte_size(@signature) - 2

  @signature_timeout_ms 100
  @byte_timeout_ms 1_000

  @spec read_header(:gen_tcp.socket()) ::
          {:ok, String.t()} | {:error, :no_proxy_header | :invalid_proxy_header}
  def read_header(socket) do
    case :gen_tcp.recv(socket, byte_size(@signature), @signature_timeout_ms) do
      {:ok, @signature} ->
        case read_fields(socket, <<>>) do
          {:ok, fields} ->
            parse_v1(fields)

          {:error, reason} ->
            Logger.warning("PROXY protocol: header line not read: #{inspect(reason)}")
            {:error, :invalid_proxy_header}
        end

      {:ok, other} ->
        # Not a PROXY header, and we have already consumed 6 bytes of whatever
        # the client actually sent — put them back before anyone else reads.
        # Dropping them left protocol detection looking at a TLS ClientHello
        # with its record header missing, which classifies as :http1 and
        # answers the handshake with a plaintext 400 (the client reports
        # `{:unsupported_record_type, 72}`); plain H1 lost its method just
        # as silently.
        restore_sniffed_bytes(socket, other)
        Logger.warning("Expected PROXY protocol header but got regular data")
        {:error, :no_proxy_header}

      {:error, :timeout} ->
        # Nothing to restore: a byte-counted `recv` that times out leaves the
        # bytes it did receive in the socket buffer for the next read.
        {:error, :no_proxy_header}

      {:error, _reason} ->
        {:error, :no_proxy_header}
    end
  end

  @doc """
  The source address of a v1 header line, given without its `PROXY `
  signature and its CRLF.
  """
  @spec parse_v1(binary()) :: {:ok, String.t()} | {:error, :invalid_proxy_header}
  def parse_v1(fields) when is_binary(fields) do
    case String.split(fields, " ", parts: 5) do
      ["TCP4", source, _destination, _source_port, _destination_port] ->
        source_address(source, &:inet.parse_ipv4strict_address/1)

      ["TCP6", source, _destination, _source_port, _destination_port] ->
        source_address(source, &:inet.parse_ipv6strict_address/1)

      _ ->
        Logger.warning("Invalid PROXY protocol header format")
        {:error, :invalid_proxy_header}
    end
  end

  defp source_address(source, parse) do
    case parse.(:binary.bin_to_list(source)) do
      {:ok, address} ->
        {:ok, address |> :inet.ntoa() |> to_string()}

      {:error, _} ->
        Logger.warning("PROXY protocol: the source is not an address of the line's family")
        {:error, :invalid_proxy_header}
    end
  end

  # Everything between the signature and the CRLF.
  defp read_fields(socket, acc) do
    case :gen_tcp.recv(socket, 1, @byte_timeout_ms) do
      {:ok, "\r"} ->
        case :gen_tcp.recv(socket, 1, @byte_timeout_ms) do
          {:ok, "\n"} -> {:ok, acc}
          _ -> {:error, :invalid_line_ending}
        end

      {:ok, _byte} when byte_size(acc) >= @max_fields_bytes ->
        {:error, :line_too_long}

      {:ok, byte} ->
        read_fields(socket, <<acc::binary, byte::binary>>)

      {:error, reason} ->
        {:error, reason}
    end
  end

  # Best-effort: an unrecv only fails on a socket that is already unusable, and
  # the caller's next read fails with it, so there is nothing to salvage beyond
  # saying why the connection became unclassifiable.
  defp restore_sniffed_bytes(socket, bytes) do
    case :gen_tcp.unrecv(socket, bytes) do
      :ok ->
        :ok

      {:error, reason} ->
        Logger.error(
          "[PROXY protocol] failed to restore #{byte_size(bytes)} sniffed bytes: " <>
            "#{inspect(reason)} — this connection can no longer be classified"
        )

        :ok
    end
  end
end
