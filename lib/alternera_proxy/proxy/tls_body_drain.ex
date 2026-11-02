defmodule AlterneraProxy.Proxy.TlsBodyDrain do
  @moduledoc """
  Reads a request body off a TLS socket and throws it away.

  A fully mocked TLS connection answers without the request body, but the
  body's bytes are still on the socket: left there, they are read as the
  next request on the same connection. A large or chunked body is drained
  piece by piece, so none of it is held in memory, and no further than its
  framing says, so a request pipelined behind it stays on the socket.

  The socket is left in `:raw` packet mode; the caller restores the mode it
  reads requests in.
  """

  @piece_bytes 65_536
  @max_line_bytes 8_192
  @chunk_size ~r/\A[0-9a-fA-F]{1,16}\z/

  @type socket :: :ssl.sslsocket()

  @doc "Drain `length` body bytes."
  @spec drain_length(socket(), non_neg_integer(), timeout()) :: :ok | {:error, term()}
  def drain_length(socket, length, timeout) do
    with :ok <- set_packet(socket, :raw) do
      discard(socket, length, timeout)
    end
  end

  @doc "Drain a chunked body through its last-chunk and trailer section."
  @spec drain_chunked(socket(), timeout()) :: :ok | {:error, term()}
  def drain_chunked(socket, timeout) do
    with {:ok, [packet_size: packet_size]} <- :ssl.getopts(socket, [:packet_size]),
         :ok <- :ssl.setopts(socket, [{:packet_size, @max_line_bytes}]) do
      result = drain_chunks(socket, timeout)

      case :ssl.setopts(socket, [{:packet_size, packet_size}]) do
        :ok -> result
        {:error, _reason} = error when result == :ok -> error
        {:error, _reason} -> result
      end
    end
  end

  defp drain_chunks(socket, timeout) do
    with {:ok, line} <- read_line(socket, timeout),
         {:ok, size} <- chunk_size(line) do
      if size == 0 do
        drain_trailers(socket, timeout)
      else
        with :ok <- drain_length(socket, size, timeout),
             :ok <- read_chunk_end(socket, timeout) do
          drain_chunks(socket, timeout)
        end
      end
    end
  end

  # Past a chunk that does not end where its size says, the framing is lost
  # and whatever follows would be read as the next request.
  defp read_chunk_end(socket, timeout) do
    case :ssl.recv(socket, byte_size("\r\n"), timeout) do
      {:ok, "\r\n"} -> :ok
      {:ok, _bytes} -> {:error, :invalid_chunk_end}
      {:error, _reason} = error -> error
    end
  end

  defp discard(_socket, 0, _timeout), do: :ok

  defp discard(socket, remaining, timeout) do
    piece = min(remaining, @piece_bytes)

    case :ssl.recv(socket, piece, timeout) do
      {:ok, _bytes} -> discard(socket, remaining - piece, timeout)
      {:error, _reason} = error -> error
    end
  end

  defp drain_trailers(socket, timeout) do
    case read_line(socket, timeout) do
      {:ok, line} when line in ["\r\n", "\n"] -> set_packet(socket, :raw)
      {:ok, _trailer} -> drain_trailers(socket, timeout)
      {:error, _reason} = error -> error
    end
  end

  defp read_line(socket, timeout) do
    with :ok <- set_packet(socket, :line),
         {:ok, line} when byte_size(line) <= @max_line_bytes <- :ssl.recv(socket, 0, timeout) do
      {:ok, line}
    else
      {:ok, _too_long} -> {:error, :chunk_line_too_long}
      {:error, _reason} = error -> error
    end
  end

  defp chunk_size(line) do
    digits = line |> String.split(";", parts: 2) |> hd() |> String.trim()

    if Regex.match?(@chunk_size, digits),
      do: {:ok, String.to_integer(digits, 16)},
      else: {:error, :invalid_chunk_size}
  end

  defp set_packet(socket, packet) do
    :ssl.setopts(socket, [{:packet, packet}])
  end
end
