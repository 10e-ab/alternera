defmodule Alternera.Proxy.ProxyProtocol do
  @moduledoc """
  Reads a PROXY protocol v1 header from a freshly accepted socket.

      PROXY TCP4 <source> <destination> <source port> <destination port>\\r\\n

  `read_header/2` returns the source address, which the listener then takes
  as the client's: the forward one in `HttpProxyServer.resolve_client_ip/1`,
  the reverse ones in `ReverseProxy.Listener.resolve_client_ip/2`, each under
  a setting of its own. The address is used as an ETS key, in log lines and
  in recorded rows, so it is returned only when it parses as an address of
  the family the line names, and in the form `:inet.ntoa/1` gives a socket's
  own peer address, an IPv4-mapped one as IPv4. A `PROXY UNKNOWN` line, which
  a balancer sends for a connection it opened itself, names no client:
  `{:ok, :unknown}`, and the socket's own address stands.

  The line is read a byte at a time, because what follows it belongs to the
  protocol detector, and is given up on at the 107 bytes the protocol allows
  a v1 line, or a second after its signature. Version 2, the binary form, is
  not parsed.

  Whether the header may be believed at all is not decided here: see "The
  PROXY protocol header" in `docs/internals/chapters/inbound-lifecycle.adoc`.
  """

  require Logger

  alias Alternera.IpBlock

  @signature "PROXY "
  # The longest v1 line, signature and CRLF included (PROXY protocol
  # specification, section 2.1).
  @max_line_bytes 107
  @max_fields_bytes @max_line_bytes - byte_size(@signature) - 2

  @signature_timeout_ms 100
  # For the whole rest of the line: one wait per byte would let a client that
  # sends a byte at a time hold the connection for as many waits as the line
  # has bytes.
  @line_timeout_ms 1_000

  @doc """
  The source address of the v1 header `socket` starts with.

  `signature_timeout_ms` is how long the first six bytes are waited for. A
  socket that starts with anything else, or with nothing in that time, gives
  `:no_proxy_header` and keeps every byte it was sent. After
  `:invalid_proxy_header` the bytes that were read are gone.
  """
  @spec read_header(:gen_tcp.socket(), timeout()) ::
          {:ok, String.t() | :unknown} | {:error, :no_proxy_header | :invalid_proxy_header}
  def read_header(socket, signature_timeout_ms \\ @signature_timeout_ms) do
    case :gen_tcp.recv(socket, byte_size(@signature), signature_timeout_ms) do
      {:ok, @signature} ->
        case read_fields(socket, <<>>, now_ms() + @line_timeout_ms) do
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
  @spec parse_v1(binary()) :: {:ok, String.t() | :unknown} | {:error, :invalid_proxy_header}
  def parse_v1(fields) when is_binary(fields) do
    case String.split(fields, " ", parts: 5) do
      ["TCP4", source, _destination, _source_port, _destination_port] ->
        source_address(source, &:inet.parse_ipv4strict_address/1)

      ["TCP6", source, _destination, _source_port, _destination_port] ->
        source_address(source, &:inet.parse_ipv6strict_address/1)

      # Whatever follows the word is to be ignored (section 2.1).
      ["UNKNOWN" | _ignored] ->
        {:ok, :unknown}

      _ ->
        Logger.warning("Invalid PROXY protocol header format")
        {:error, :invalid_proxy_header}
    end
  end

  # An IPv4-mapped source (`::ffff:203.0.113.7`) is folded to IPv4: a balancer
  # that listens on a dual-stack socket names its IPv4 clients that way, and
  # the address is compared as text with the ones reserved to clients.
  defp source_address(source, parse) do
    case parse.(:binary.bin_to_list(source)) do
      {:ok, address} ->
        {:ok, address |> IpBlock.parse_address() |> :inet.ntoa() |> to_string()}

      {:error, _} ->
        Logger.warning("PROXY protocol: the source is not an address of the line's family")
        {:error, :invalid_proxy_header}
    end
  end

  # Everything between the signature and the CRLF.
  defp read_fields(socket, acc, deadline) do
    case read_byte(socket, deadline) do
      {:ok, "\r"} ->
        case read_byte(socket, deadline) do
          {:ok, "\n"} -> {:ok, acc}
          _ -> {:error, :invalid_line_ending}
        end

      {:ok, _byte} when byte_size(acc) >= @max_fields_bytes ->
        {:error, :line_too_long}

      {:ok, byte} ->
        read_fields(socket, <<acc::binary, byte::binary>>, deadline)

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp read_byte(socket, deadline),
    do: :gen_tcp.recv(socket, 1, max(deadline - now_ms(), 0))

  defp now_ms, do: System.monotonic_time(:millisecond)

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
