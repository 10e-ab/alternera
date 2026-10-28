# Load-test configuration
# Loaded via Code.require_file from load_test.exs (AFTER Mix.install).

defmodule LoadTest.NestedTls do
  @moduledoc """
  Runs a CLIENT TLS handshake *inside* an already-established outer
  `:sslsocket` — the load-test mirror of the proxy's
  `AlterneraProxy.Proxy.SecureIngress.TlsInTls`.

  ## Why this exists

  Feature 029 puts TLS on the proxy port, so a CONNECT tunnel opened there
  carries the target's TLS *inside* the proxy leg's TLS. Mint cannot dial
  that: for an `:https` target through an `:https` proxy it raises "nested SSL
  sessions are not supported", and it does so only after the CONNECT has
  already succeeded. `:ssl` has no such objection as long as its transport is
  not a `gen_tcp` port — so a proxy process owns the outer socket and
  masquerades as the inner handshake's transport (`cb_info`), exactly as the
  server side does for interception.

  A loopback socket pair with a byte pump is the documented alternative and
  would be simpler, but it adds a real localhost hop (~328 µs/MB, measured in
  `specs/029-secure-forward-proxy/perf_spike.exs`) to the very path whose
  throughput we are trying to measure. It would contaminate the result.

  ## Usage

      {:ok, inner, proxy} = NestedTls.connect(outer_ssl, ssl_opts, leftover, 10_000)

  `leftover` is any inner-handshake bytes already read off the outer socket —
  the server's first response bytes routinely arrive glued to the CONNECT
  reply, and they are no longer in the socket to be re-read.

  The caller MUST own `outer`; ownership transfers to the proxy. On success
  the proxy runs for the life of the tunnel and the caller owns `inner`.

  ## The correctness recipe

  Ported verbatim from the server side, where each rule was learned from a
  specific failure:

    * **`{active, N}` is a re-arming counter, not a boolean.** `:ssl` drives
      the transport with `{active, N}`; the proxy decrements per delivered
      message and emits `{PassiveTag, Socket}` at zero. Treating it as
      `true`/`once` desynchronizes the two sides and surfaces as a
      `malformed_data` alert. As in `inet`, a new `{active, N}` while already
      active ADDS to the remaining count.
    * **`getopts` must report real values** — `:ssl` reasons about its own
      framing from `mode`, `packet`, `header` and `active`.
    * **Buffer until the owner is named**, or bytes arriving before
      `controlling_process/2` are lost.
    * **The passive `recv` path must work**, including a reply deferred until
      enough bytes arrive.
    * **The `Socket` term is the proxy pid**, so active messages take the
      shape `{DataTag, ProxyPid, Data}`.
  """

  require Logger

  @data_tag :nested_tls
  @closed_tag :nested_tls_closed
  @error_tag :nested_tls_error
  @passive_tag :nested_tls_passive

  @cb_info {LoadTest.NestedTlsCb, @data_tag, @closed_tag, @error_tag, @passive_tag}

  @doc """
  Perform the inner CLIENT handshake and return the decrypted socket.

  `ssl_opts` are client options for the inner handshake (SNI, ALPN, verify);
  `cb_info` is supplied here and must not be passed in.

  Returns `{:ok, inner_sslsocket, proxy_pid}`, or `{:error, reason}` with the
  proxy already stopped and the outer socket left open for the caller.
  """
  def connect(outer, ssl_opts, leftover \\ <<>>, timeout \\ 10_000) do
    with {:ok, proxy} <- start(outer, leftover) do
      case :ssl.connect(proxy, [cb_info: @cb_info] ++ ssl_opts, timeout) do
        {:ok, inner} ->
          {:ok, inner, proxy}

        {:error, reason} ->
          stop(proxy)
          {:error, reason}
      end
    end
  end

  @doc "Start a transport proxy owning `outer`, seeded with `leftover` bytes."
  def start(outer, leftover \\ <<>>) when is_binary(leftover) do
    caller = self()

    proxy =
      spawn(fn ->
        # Wait for ownership before arming: active messages for a socket we do
        # not yet own would be delivered to the caller and lost.
        receive do
          {:nested_tls_owned, ^caller} ->
            case :ssl.setopts(outer, active: true) do
              :ok ->
                loop(%{
                  outer: outer,
                  owner: nil,
                  active: false,
                  buf: leftover,
                  pending: nil,
                  closed: false
                })

              {:error, reason} ->
                Logger.error(
                  "[NestedTls] could not arm the outer socket for the inner " <>
                    "handshake: #{inspect(reason)}"
                )

                exit(:normal)
            end
        after
          5_000 ->
            Logger.error("[NestedTls] ownership of the outer socket was never handed over")
            exit(:normal)
        end
      end)

    case :ssl.controlling_process(outer, proxy) do
      :ok ->
        send(proxy, {:nested_tls_owned, caller})
        {:ok, proxy}

      {:error, reason} ->
        Process.exit(proxy, :kill)
        {:error, {:controlling_process_failed, reason}}
    end
  end

  @doc "Stop a proxy without closing the outer socket."
  def stop(proxy) when is_pid(proxy) do
    send(proxy, :nested_tls_stop)
    :ok
  end

  ## ── proxy loop ──────────────────────────────────────────────────────────

  defp loop(state) do
    receive do
      {:cb, from, ref, request} ->
        state
        |> handle_call(from, ref, request)
        |> loop()

      {:cb_cancel_recv, from} ->
        state
        |> cancel_recv(from)
        |> loop()

      {:ssl, outer, data} when outer == state.outer ->
        %{state | buf: state.buf <> data}
        |> serve()
        |> loop()

      {:ssl_closed, outer} when outer == state.outer ->
        # Drain what is buffered BEFORE reporting closure, or the last records
        # of a response are lost when a peer closes promptly after writing.
        state = serve(%{state | closed: true})
        notify_closed(state)
        loop(state)

      {:ssl_error, outer, reason} when outer == state.outer ->
        notify(state, {@error_tag, self(), reason})
        loop(%{state | closed: true})

      :nested_tls_stop ->
        exit(:normal)

      _other ->
        loop(state)
    end
  end

  defp handle_call(state, from, ref, {:send, data}) do
    reply(from, ref, :ssl.send(state.outer, data))
    state
  end

  defp handle_call(state, from, ref, {:recv, length}) do
    serve(%{state | pending: {from, ref, length}})
  end

  defp handle_call(state, from, ref, {:setopts, opts}) do
    state =
      case Keyword.fetch(opts, :active) do
        {:ok, active} -> %{state | active: merge_active(state.active, active)}
        :error -> state
      end

    reply(from, ref, :ok)
    serve(state)
  end

  defp handle_call(state, from, ref, {:getopts, opts}) do
    reply(from, ref, {:ok, Enum.map(opts, &getopt(state, &1))})
    state
  end

  defp handle_call(state, from, ref, {:controlling_process, pid}) do
    reply(from, ref, :ok)
    serve(%{state | owner: pid})
  end

  defp handle_call(state, from, ref, :peername) do
    reply(from, ref, :ssl.peername(state.outer))
    state
  end

  defp handle_call(state, from, ref, :sockname) do
    reply(from, ref, :ssl.sockname(state.outer))
    state
  end

  defp handle_call(state, from, ref, :port) do
    reply(from, ref, {:ok, 0})
    state
  end

  defp handle_call(state, from, ref, :close) do
    reply(from, ref, :ssl.close(state.outer))
    exit(:normal)
  end

  # `:ssl` reads these back and reasons about framing from them — real values
  # only.
  defp getopt(state, :active), do: {:active, state.active}
  defp getopt(_state, :mode), do: {:mode, :binary}
  defp getopt(_state, :packet), do: {:packet, 0}
  defp getopt(_state, :packet_size), do: {:packet_size, 0}
  defp getopt(_state, :header), do: {:header, 0}
  defp getopt(_state, other), do: {other, []}

  # `inet` semantics: a new count while already counting ADDS.
  defp merge_active(current, new) when is_integer(current) and is_integer(new),
    do: min(current + new, 32_767)

  defp merge_active(_current, new), do: new

  ## ── delivery ────────────────────────────────────────────────────────────

  defp serve(%{pending: {from, ref, length}, buf: buf} = state)
       when buf != <<>> and (length == 0 or byte_size(buf) >= length) do
    take = if length == 0, do: byte_size(buf), else: length
    <<chunk::binary-size(^take), rest::binary>> = buf
    reply(from, ref, {:ok, chunk})
    serve(%{state | buf: rest, pending: nil})
  end

  # Matches `gen_tcp`: a partial buffer is discarded rather than short-returned.
  defp serve(%{pending: {from, ref, _length}, closed: true} = state) do
    reply(from, ref, {:error, :closed})
    serve(%{state | pending: nil})
  end

  defp serve(%{buf: buf, owner: owner, active: active} = state)
       when buf != <<>> and owner != nil and active != false do
    notify(state, {@data_tag, self(), buf})
    serve(%{state | buf: <<>>, active: decrement_active(state, active)})
  end

  defp serve(state), do: state

  defp decrement_active(state, :once) do
    notify(state, {@passive_tag, self()})
    false
  end

  defp decrement_active(state, count) when is_integer(count) and count <= 1 do
    notify(state, {@passive_tag, self()})
    false
  end

  defp decrement_active(_state, count) when is_integer(count), do: count - 1
  defp decrement_active(_state, true), do: true

  defp cancel_recv(%{pending: {from, _ref, _length}} = state, from), do: %{state | pending: nil}
  defp cancel_recv(state, _from), do: state

  defp notify_closed(%{owner: nil} = state), do: state

  defp notify_closed(state) do
    notify(state, {@closed_tag, self()})
    state
  end

  defp notify(%{owner: nil}, _message), do: :ok
  defp notify(%{owner: owner}, message), do: send(owner, message)

  defp reply(from, ref, reply), do: send(from, {:cb_reply, ref, reply})
end
