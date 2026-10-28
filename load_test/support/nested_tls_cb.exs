# Load-test configuration
# Loaded via Code.require_file from load_test.exs (AFTER Mix.install).

defmodule LoadTest.NestedTlsCb do
  @moduledoc """
  `cb_info` callback module for CLIENT-side nested TLS — the load-test mirror
  of the proxy's own `AlterneraProxy.Proxy.SecureIngress.TlsInTlsCb`.

  Measuring the secure forward proxy's CONNECT paths means speaking TLS
  *inside* the TLS leg, and Mint refuses that outright
  (`Mint.Core.Transport.SSL.upgrade/5` raises "nested SSL sessions are not
  supported"). `:ssl` itself is willing, provided it is handed a transport
  that is not a `gen_tcp` port: every call below is forwarded as a message to
  a `LoadTest.NestedTls` proxy process that owns the OUTER socket, and the
  "socket" term `:ssl` holds is that process's pid.

  The behavioral contract is the server side's, verbatim — `{active, N}` is a
  re-arming counter, `getopts/2` must report real values, and delivery is
  buffered until `controlling_process/2` names an owner. See
  `LoadTest.NestedTls` for what each one prevents.

  Not called by test code — only by `:ssl`.
  """

  @call_timeout 15_000

  @doc "Write plaintext-side bytes out through the outer TLS socket."
  def send(proxy, data), do: call(proxy, {:send, data})

  @doc """
  Passive read of `length` bytes (`0` = whatever is available).

  Served asynchronously by the proxy; a timeout cancels the pending read so a
  late reply cannot be delivered against a stale request.
  """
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
  def setopts(proxy, opts), do: call(proxy, {:setopts, opts})

  @doc "Read transport options back. MUST report real values."
  def getopts(proxy, opts), do: call(proxy, {:getopts, opts})

  @doc "Name the process that active-mode messages are delivered to."
  def controlling_process(proxy, pid), do: call(proxy, {:controlling_process, pid})

  @doc "Peer address of the OUTER connection (the proxy we dialed)."
  def peername(proxy), do: call(proxy, :peername)

  @doc "Local address of the OUTER connection."
  def sockname(proxy), do: call(proxy, :sockname)

  @doc "There is no underlying port; reported as `0`."
  def port(proxy), do: call(proxy, :port)

  @doc "Close the inner transport, tearing down the outer connection too."
  def close(proxy), do: call(proxy, :close)

  defp call(proxy, message), do: request(proxy, message, @call_timeout)

  # Monitored so a dead proxy fails fast as `:closed` rather than stalling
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
