defmodule ReactiveProxy.Proxy.SecureIngress.TlsInTls do
  @moduledoc """
  Runs an inner (MITM) TLS server handshake *inside* an already-established
  outer `:sslsocket` — feature 029 Amendment 5, research R11.

  ## Why this exists

  `:ssl.handshake/3` attaches to a `gen_tcp` port, never to an `:sslsocket`,
  so the inner TLS of a CONNECT tunnel arriving on the TLS leg cannot be
  terminated directly. That limitation is what made CONNECT-over-TLS blind
  passthrough when feature 029 shipped. It is worked around here by handing
  `:ssl` a custom transport (`cb_info`): a proxy process owns the outer
  socket and masquerades as the inner handshake's transport, so inner records
  travel proxy → outer TLS → client entirely inside the BEAM.

  The alternative — a loopback TCP socket pair with a byte pump — also works
  and is kept as a proven fallback in
  `specs/029-secure-forward-proxy/tls_in_tls_spike.exs`. It was rejected for
  production because each intercepted tunnel would cost 2 extra file
  descriptors plus up to ~1 MB of kernel socket buffers, and ~328 µs/MB of
  copying; this transport passes binaries by reference and adds no fds.

  ## Usage

      {:ok, inner, proxy} = TlsInTls.handshake(outer_ssl, ssl_opts, leftover, 10_000)

  `leftover` is any inner-handshake bytes already read off the outer socket
  (the ClientHello commonly arrives glued to the CONNECT head) — passing them
  is required, since they are no longer in the socket to be re-read.

  The caller MUST own `outer_ssl`; ownership transfers to the proxy. On
  success the proxy keeps running for the life of the tunnel and the caller
  owns `inner`. On failure the proxy is stopped and the outer socket is left
  open for the caller to answer on or close.

  ## The correctness recipe (research R11)

  Each of these was learned from a specific failure, and removing any one of
  them reintroduces it:

    * **`{active, N}` is a re-arming counter, not a boolean.** `:ssl` drives
      the transport with `{active, N}` (N=100 observed). The proxy decrements
      per delivered message and emits `{PassiveTag, Socket}` at zero, after
      which `:ssl` re-arms. Treating it as `true`/`once` desynchronizes the
      two sides and surfaces as a `malformed_data` alert during the inner
      handshake. As in `inet`, a new `{active, N}` while already active ADDS
      to the remaining count.
    * **`getopts` must report real values.** `:ssl` reads `mode`, `packet`,
      `header` and `active` back and reasons about its own framing from them.
    * **Buffer until the owner is named.** The inner ClientHello can arrive
      before `:ssl` calls `controlling_process/2`; bytes dropped in that
      window fail the handshake.
    * **The passive `recv` path must work too**, including a reply deferred
      until enough bytes have arrived — `:ssl` uses it around the handshake
      edges.
    * **The `Socket` term is the proxy pid**, so active messages take the
      shape `{DataTag, ProxyPid, Data}`.

  Cross-checked against Gun's `gun_tls_proxy` / `gun_tls_proxy_cb`, which
  solve the same problem client-side.
  """

  require Logger

  alias ReactiveProxy.Proxy.SecureIngress.TlsInTlsCb

  @data_tag :tls_in_tls
  @closed_tag :tls_in_tls_closed
  @error_tag :tls_in_tls_error
  @passive_tag :tls_in_tls_passive

  @cb_info {TlsInTlsCb, @data_tag, @closed_tag, @error_tag, @passive_tag}

  @typedoc "The proxy process that stands in for the inner transport socket."
  @type proxy :: pid()

  @doc """
  Terminate the inner TLS of a tunnel and return the decrypted socket.

  `ssl_opts` are server options for the inner handshake (the minted MITM leaf,
  versions, ALPN). `cb_info` is supplied here and must not be passed in.

  Returns `{:ok, inner_sslsocket, proxy_pid}`, or `{:error, reason}` with the
  proxy already stopped.
  """
  @spec handshake(:ssl.sslsocket(), keyword(), binary(), timeout()) ::
          {:ok, :ssl.sslsocket(), proxy()} | {:error, term()}
  def handshake(outer, ssl_opts, leftover \\ <<>>, timeout \\ 10_000) do
    with {:ok, proxy} <- start(outer, leftover) do
      case :ssl.handshake(proxy, [cb_info: @cb_info] ++ ssl_opts, timeout) do
        {:ok, inner} ->
          {:ok, inner, proxy}

        {:error, reason} ->
          # The proxy is torn down but the OUTER socket deliberately is not:
          # the caller still needs it to answer or close, and closing it here
          # would race that decision.
          stop(proxy)
          {:error, reason}
      end
    end
  end

  @doc """
  Start a transport proxy owning `outer`, seeded with `leftover` bytes.

  Exposed for tests and for callers that want to drive `:ssl.handshake/3`
  themselves; `handshake/4` is the normal entry point.
  """
  @spec start(:ssl.sslsocket(), binary()) :: {:ok, proxy()} | {:error, term()}
  def start(outer, leftover \\ <<>>) when is_binary(leftover) do
    caller = self()

    proxy =
      spawn_link(fn ->
        # Wait for ownership before arming: active messages for a socket we do
        # not yet own would be delivered to the caller and lost.
        # Both failure paths below exit :normal after logging. They are linked
        # to the connection handler, and an abnormal exit would kill it
        # mid-flight — skipping its own teardown — when the correct outcome is
        # simply that the handshake fails and the caller decides what to do.
        receive do
          {:tls_in_tls_owned, ^caller} ->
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
                  "[TlsInTls] could not arm the outer socket for the inner " <>
                    "handshake: #{inspect(reason)}"
                )

                exit(:normal)
            end
        after
          5_000 ->
            Logger.error("[TlsInTls] ownership of the outer socket was never handed over")
            exit(:normal)
        end
      end)

    case :ssl.controlling_process(outer, proxy) do
      :ok ->
        send(proxy, {:tls_in_tls_owned, caller})
        {:ok, proxy}

      {:error, reason} ->
        Logger.error(
          "[TlsInTls] could not hand the outer socket to the transport proxy: #{inspect(reason)}"
        )

        Process.unlink(proxy)
        Process.exit(proxy, :kill)
        {:error, {:controlling_process_failed, reason}}
    end
  end

  @doc """
  Stop a proxy without closing the outer socket.

  Exits `:normal` so a codec that traps exits is not torn down by a linked
  helper going away (the orderly-exit convention the streaming codecs rely
  on).
  """
  @spec stop(proxy()) :: :ok
  def stop(proxy) when is_pid(proxy) do
    send(proxy, :tls_in_tls_stop)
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
        # Drain what is already buffered BEFORE reporting closure, or the last
        # records of a response are lost whenever a peer closes promptly after
        # writing. Closure is announced exactly once, here.
        state = serve(%{state | closed: true})
        notify_closed(state)
        # Then STOP. The outer socket is gone and the buffer is drained, so
        # nothing can ever arrive on this transport again — looping would park
        # a process on a mailbox that stays empty forever. That is a real leak,
        # one process per tunnel: `:ssl` may tear the inner connection down
        # without calling `close/1` on this transport, and the linked
        # connection handler usually exits `:normal`, which does not propagate
        # over a link. Exiting `:normal` ourselves keeps the orderly-exit
        # convention the codecs rely on, and any later callback from `:ssl`
        # fails fast as `{:error, :closed}` via TlsInTlsCb's monitor.
        exit(:normal)

      {:ssl_error, outer, reason} when outer == state.outer ->
        state = %{state | closed: true}
        notify(state, {@error_tag, self(), reason})
        # `serve/1` so a already-pending passive read is answered with
        # `{:error, :closed}` now, instead of blocking `:ssl` for the whole
        # TlsInTlsCb call timeout. Then stop, for the same reason as above.
        _ = serve(state)
        exit(:normal)

      :tls_in_tls_stop ->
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
  # only. Unknown options answer `[]`, matching the proven spike.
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

  # A pending passive read wins over active delivery; otherwise deliver to the
  # owner if one is named and active mode allows it. Called after every event
  # that can change the buffer, the owner, or the active count.

  # A deferred read that can now be satisfied.
  defp serve(%{pending: {from, ref, length}, buf: buf} = state)
       when buf != <<>> and (length == 0 or byte_size(buf) >= length) do
    take = if length == 0, do: byte_size(buf), else: length
    <<chunk::binary-size(^take), rest::binary>> = buf
    reply(from, ref, {:ok, chunk})
    serve(%{state | buf: rest, pending: nil})
  end

  # A deferred read that can never be satisfied now the peer is gone. Matches
  # `gen_tcp`: a partial buffer is discarded rather than short-returned.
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
