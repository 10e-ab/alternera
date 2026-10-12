defmodule ReactiveProxy.Proxy.LingeringClose do
  @moduledoc """
  Closes an inbound HTTP/1.1 connection after a closing response without
  resetting it under a client that is still sending (RFC 9112 §9.6).

  A refusal answered at the head (`413` for a `Content-Length` over a body
  limit, `431`, a `400`) leaves the request body unread. Closing a socket
  with unread bytes in its receive buffer, or with bytes still arriving,
  makes the kernel send an RST instead of a FIN, and a client still writing
  its upload loses the response it has not read yet: it sees a reset on its
  next write and never the status.

  Over TCP, `close/2` shuts down the write side first (a FIN after the
  response, so a client reading to the end of the stream finishes at
  once), then reads and discards what the client sends until it closes its
  side, and only then closes the socket. When the client has already
  closed, the drain ends at its first read.

  TLS has no half-close to use: `:ssl.shutdown(s, :write)` sends a
  `close_notify`, and a TLS 1.2 peer, or OTP's own client at any version,
  answers it by closing its write side too, which fails the upload just as
  the reset did. Without it, a client reading a response delimited by the
  close would wait out the whole drain. So a TLS socket lingers only when
  request bytes arrive within a short grace (`:tls_grace_ms`, default 50 ms),
  the mark of a client still sending, and is then drained without a
  `close_notify`; otherwise it is closed after the grace. A client that
  sends nothing within the grace and resumes later is not covered.

  The drain is bounded in time (`:linger_ms`, default 2000 ms) and in bytes
  (`:max_bytes`, default 16 MiB), so a slow or endless client cannot hold
  the connection; past either bound the socket is closed as before.
  """

  require Logger

  @linger_ms 2_000
  @max_bytes 16 * 1024 * 1024
  @tls_grace_ms 50

  @type outcome :: :closed | :idle | :timeout | :limit | {:error, term()}

  @doc """
  Half-closes `socket`, drains it within the bounds, then closes it.

  Returns how the drain ended and how many bytes it discarded: `:closed`
  (the client closed its side), `:idle` (a TLS socket that received nothing
  within the grace, closed without a drain), `:timeout` (`:linger_ms` passed), `:limit`
  (`:max_bytes` read) or `{:error, reason}`.
  """
  @spec close(:gen_tcp.socket() | :ssl.sslsocket(), keyword()) ::
          {outcome(), non_neg_integer()}
  def close(socket, opts \\ []) do
    linger_ms = Keyword.get(opts, :linger_ms, @linger_ms)
    max_bytes = Keyword.get(opts, :max_bytes, @max_bytes)
    deadline = System.monotonic_time(:millisecond) + linger_ms
    tls_grace_ms = Keyword.get(opts, :tls_grace_ms, @tls_grace_ms)
    {mod, setopts} = transport(socket)

    # The drain reads with recv/3: a socket left in active mode would hand the
    # bytes to the mailbox instead, and an `:http_bin` packet mode would parse
    # them. Anything buffered in the old mode is read as raw bytes and
    # discarded with the rest. Failing here means the socket is already gone;
    # the shutdown below says so.
    _ = setopts.(socket, active: false, packet: :raw)

    outcome =
      case start_linger(mod, socket, tls_grace_ms) do
        :ok ->
          drain(mod, socket, deadline, max_bytes, 0)

        {:pending, data} ->
          drain(mod, socket, deadline, max_bytes, IO.iodata_length(data))

        :idle ->
          {:idle, 0}

        {:error, reason} when reason in [:closed, :enotconn] ->
          {:closed, 0}

        {:error, reason} ->
          Logger.warning("[LingeringClose] write-side shutdown failed: #{inspect(reason)}")
          {{:error, reason}, 0}
      end

    _ = mod.close(socket)
    outcome
  end

  defp start_linger(:gen_tcp, socket, _tls_grace_ms), do: :gen_tcp.shutdown(socket, :write)

  # No shutdown over TLS (see the moduledoc): drain only a client whose bytes
  # arrive within the grace.
  defp start_linger(:ssl, socket, tls_grace_ms) do
    case :ssl.recv(socket, 0, tls_grace_ms) do
      {:ok, data} -> {:pending, data}
      {:error, :timeout} -> :idle
      {:error, _reason} = error -> error
    end
  end

  defp drain(_mod, _socket, _deadline, max_bytes, bytes) when bytes >= max_bytes,
    do: {:limit, bytes}

  defp drain(mod, socket, deadline, max_bytes, bytes) do
    case deadline - System.monotonic_time(:millisecond) do
      left when left <= 0 ->
        {:timeout, bytes}

      left ->
        case mod.recv(socket, 0, left) do
          {:ok, data} ->
            drain(mod, socket, deadline, max_bytes, bytes + IO.iodata_length(data))

          {:error, :closed} ->
            {:closed, bytes}

          {:error, :timeout} ->
            {:timeout, bytes}

          {:error, reason} ->
            Logger.warning(
              "[LingeringClose] drain stopped after #{bytes} bytes: #{inspect(reason)}"
            )

            {{:error, reason}, bytes}
        end
    end
  end

  defp transport(socket) when is_port(socket), do: {:gen_tcp, &:inet.setopts/2}
  defp transport(_sslsocket), do: {:ssl, &:ssl.setopts/2}
end
