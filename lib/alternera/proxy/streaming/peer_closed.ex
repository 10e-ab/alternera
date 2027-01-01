defmodule Alternera.Proxy.Streaming.PeerClosed do
  @moduledoc """
  Whether a client has closed its side of a connection, read from the
  kernel's TCP state without reading the socket: a request body still
  unread on it stays there.

  An HTTP/1.1 connection waiting in the held-bytes budget's line
  (`HeldBytesBudget.claim_waiting/3`) asks this every quarter second, so a
  client that hung up leaves the line instead of keeping its place for the
  whole wait. A peer's FIN moves the connection out of ESTABLISHED (to
  CLOSE_WAIT) as soon as it arrives, data unread or not. It arrives behind
  the bytes the client sent before it, so it is seen only when those fit
  the receive window: always for a response's wait (the client has sent
  its request and waits for the answer), and for a request's wait when the
  body still on the wire is small (on Linux, up to about 120 KB with the
  default buffers). A larger upload's FIN waits behind its unread body,
  and its claim waits out the line as before.

  The state comes from the `TCP_INFO` socket option on Linux and
  `TCP_CONNECTION_INFO` on macOS, the first byte of each being the state.
  `closed?/2` answers `false` where the state is not available: another
  system, or a transport that ignores the option. Any state but ESTABLISHED
  counts as closed, and so does a socket that refuses the question: that is
  how one closed under the connection answers, and, over TLS, one whose
  client has hung up (`:ssl` closes the socket when it sees the FIN).

  Over TLS the question is a call to the connection's own process, so it is
  asked only while a claim waits, never for one that is granted at once.

  A client that only half-closes (shuts its writing side and still reads
  the response) reads as closed too. What that costs is the wait: the
  claim leaves the line and the body is not held, as when the wait runs
  out, so such a client is still answered, without its body steps.
  """

  # IPPROTO_TCP; the option and the ESTABLISHED value per system.
  @tcp 6
  @linux {11, 1}
  @darwin {0x106, 4}

  @doc "Whether the peer of `socket` has closed its side."
  @spec closed?(:tcp | :tls, term()) :: boolean()
  def closed?(transport, socket) do
    case os_option() do
      nil -> false
      {option, established} -> closed?(transport, socket, option, established)
    end
  end

  defp closed?(transport, socket, option, established) do
    case getopts(transport, socket, [{:raw, @tcp, option, 1}]) do
      {:ok, [{:raw, @tcp, ^option, <<state, _::binary>>}]} -> state != established
      {:ok, _no_state} -> false
      {:error, _gone} -> true
    end
  catch
    _kind, _reason -> true
  end

  defp os_option do
    case :os.type() do
      {:unix, :linux} -> @linux
      {:unix, :darwin} -> @darwin
      _other -> nil
    end
  end

  defp getopts(:tcp, socket, opts), do: :inet.getopts(socket, opts)
  defp getopts(:tls, socket, opts), do: :ssl.getopts(socket, opts)
end
