defmodule AlterneraProxy.Proxy.SecureIngress.TlsInTlsCb do
  @moduledoc """
  `cb_info` callback module for the inner (MITM) TLS handshake on the secure
  ingress — feature 029 Amendment 5, research R11.

  OTP's `:ssl` drives its transport through a callback module rather than
  always talking to a `gen_tcp` port. This module is that callback: every
  call is forwarded as a message to a `TlsInTls` proxy process, and the
  "socket" term `:ssl` holds is that process's **pid**. The proxy owns the
  OUTER `:sslsocket`, so the inner TLS records travel proxy → outer TLS →
  client with no intermediate socket, no extra file descriptors and no kernel
  buffering (the loopback-socket-pair alternative is documented as the
  fallback in `TlsInTls`).

  This is the server-side analogue of Gun's `gun_tls_proxy_cb` (which is
  client-side). Behavioral contract — all of it load-bearing, see
  `TlsInTls` for the failure modes each item prevents:

    * `recv/3` is synchronous from `:ssl`'s point of view but is served
      asynchronously by the proxy: the reply arrives when enough bytes have
      buffered, and a timeout cancels the pending read so a late reply can
      never be delivered against a stale request.
    * `getopts/2` returns REAL values. Returning junk corrupts `:ssl`'s view
      of its own flow control and surfaces as a `malformed_data` alert.
    * `controlling_process/2` is what names the owner; until it is called the
      proxy buffers rather than delivering.

  Not called by application code — only by `:ssl` itself.
  """

  @typedoc "The proxy process standing in for a socket."
  @type socket :: pid()

  @call_timeout 15_000

  # A send is bounded by the outer socket's own `send_timeout`
  # (`TlsInTls.@outer_send_timeout`, 30 s), after which the proxy answers
  # `{:error, :timeout}` and closes the transport. Wait past that, so `:ssl`
  # gets that answer instead of a call timeout that leaves it holding a
  # transport it believes is still open.
  @send_call_timeout 35_000

  @doc "Write plaintext-side bytes out through the outer TLS socket."
  @spec send(socket(), iodata()) :: :ok | {:error, term()}
  def send(proxy, data), do: request(proxy, {:send, data}, @send_call_timeout)

  @doc """
  Passive read of `length` bytes (`0` = whatever is available).

  The proxy defers its reply until the request can be satisfied; on timeout
  the pending read is cancelled so the proxy does not later answer into a
  mailbox that has stopped listening.
  """
  @spec recv(socket(), non_neg_integer(), timeout()) :: {:ok, binary()} | {:error, term()}
  def recv(proxy, length, timeout) do
    case request(proxy, {:recv, length}, timeout) do
      {:error, :timeout} = timed_out ->
        Kernel.send(proxy, {:cb_cancel_recv, self()})
        timed_out

      reply ->
        reply
    end
  end

  @doc "Set transport options; `:active` drives the delivery mode."
  @spec setopts(socket(), keyword()) :: :ok | {:error, term()}
  def setopts(proxy, opts), do: call(proxy, {:setopts, opts})

  @doc "Read transport options back. MUST report real values."
  @spec getopts(socket(), [atom()]) :: {:ok, keyword()} | {:error, term()}
  def getopts(proxy, opts), do: call(proxy, {:getopts, opts})

  @doc "Name the process that active-mode messages are delivered to."
  @spec controlling_process(socket(), pid()) :: :ok | {:error, term()}
  def controlling_process(proxy, pid), do: call(proxy, {:controlling_process, pid})

  @doc "Peer address of the OUTER connection (the real client)."
  @spec peername(socket()) :: {:ok, {:inet.ip_address(), :inet.port_number()}} | {:error, term()}
  def peername(proxy), do: call(proxy, :peername)

  @doc "Local address of the OUTER connection."
  @spec sockname(socket()) :: {:ok, {:inet.ip_address(), :inet.port_number()}} | {:error, term()}
  def sockname(proxy), do: call(proxy, :sockname)

  @doc "There is no underlying port; reported as `0`."
  @spec port(socket()) :: {:ok, 0}
  def port(proxy), do: call(proxy, :port)

  @doc "Close the inner transport, which tears down the outer connection too."
  @spec close(socket()) :: :ok
  def close(proxy), do: call(proxy, :close)

  @doc """
  Half-close the transport, forwarded to the OUTER socket.

  `:ssl` calls this whenever the connection above it half-closes — an
  orderly WebSocket close handshake propagating a `:write` shutdown is the
  common case. Omitting it does not degrade gracefully: `ssl_gen_statem`
  invokes the callback unconditionally, so a missing clause raises inside
  the ssl process, which dies and answers the peer with a fatal
  `internal_error` alert instead of a clean close.
  """
  @spec shutdown(socket(), :read | :write | :read_write) :: :ok | {:error, term()}
  def shutdown(proxy, how), do: call(proxy, {:shutdown, how})

  @doc """
  Wire-level counters, answered from the OUTER socket — the inner records
  ride it, so its byte counts are the closest available truth.

  Reached only through the public `:ssl.getstat/1,2` (nothing inside
  `ssl_gen_statem` calls it). Today every caller in this codebase reads
  stats from UPSTREAM sockets, so no inner socket arrives here — but the
  callback exists because the miss would raise rather than return an
  error, and `ConnectionRecorder.socket_byte_stats/2` promises a
  best-effort `%{}` instead.
  """
  @spec getstat(socket(), [atom()]) :: {:ok, [{atom(), integer()}]} | {:error, term()}
  def getstat(proxy, options), do: call(proxy, {:getstat, options})

  defp call(proxy, message), do: request(proxy, message, @call_timeout)

  # Monitored so a dead proxy fails fast as `:closed` instead of stalling
  # `:ssl` for the full call timeout on every subsequent operation.
  defp request(proxy, message, timeout) do
    monitor = Process.monitor(proxy)
    ref = make_ref()
    Kernel.send(proxy, {:cb, self(), ref, message})

    try do
      receive do
        {:cb_reply, ^ref, reply} -> reply
        {:DOWN, ^monitor, :process, ^proxy, _reason} -> {:error, :closed}
      after
        timeout -> {:error, :timeout}
      end
    after
      Process.demonitor(monitor, [:flush])
    end
  end
end
