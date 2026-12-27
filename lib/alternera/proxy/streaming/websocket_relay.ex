defmodule Alternera.Proxy.Streaming.WebSocketRelay do
  @moduledoc """
  Bidirectional raw-byte relay for WebSocket sessions on the byte-
  faithful HTTP/1.1 path (spec § 021-implement-a-byte FR-019g–j).

  After `ByteFaithfulForward` has streamed a `101 Switching Protocols`
  response head verbatim to the client, this module takes over the
  inbound + upstream sockets and copies bytes between them in both
  directions until either side closes. WebSocket frames are NOT
  decoded — bytes are copied as-is, preserving masking-key bytes,
  per-message-deflate state, frame fragmentation, and frame ordering
  (FR-019i).

  ## Design

  One process per direction. Each direction's process owns its source
  socket (via `controlling_process`) and uses `active: :once` for
  message-driven receive. When the source delivers data, the process
  pushes it to the destination via a blocking `send`; if the
  destination blocks, the source's `active: :once` is not re-armed,
  the kernel buffer fills, and TCP backpressure naturally throttles
  the sender. The two directions run independently — a slow client
  does not block server→client traffic and vice versa.

  When one direction terminates, the relay shuts down the *write*
  half of the other direction's destination socket so the peer sees a
  FIN, then waits a short window for the other direction to drain in-
  flight bytes and exit cleanly. After both directions exit, the
  relay closes both sockets and returns a summary.
  """

  require Logger

  alias Alternera.Proxy.ConnectionTracker
  alias Alternera.Proxy.WebSocketFrameRecorder

  @drain_timeout_ms 2_000
  # How long each direction has to report once the session's simulation is
  # over, before the sockets are closed under it.
  @over_ms 250

  @type socket :: :gen_tcp.socket() | :ssl.sslsocket()
  @type close_reason ::
          :client_close
          | :upstream_close
          | :half_close
          | :reset
          | :peer_send_failed
          | :recording_stopped
          | :simulation_over
  @type summary :: %{
          bytes_client_to_upstream: non_neg_integer(),
          bytes_upstream_to_client: non_neg_integer(),
          duration_us: non_neg_integer(),
          close_reason: close_reason()
        }

  @doc """
  Run the bidirectional relay until both sockets close. The calling
  process must currently own (or be able to grant `controlling_process`
  to subprocesses for) both `inbound` and `upstream`. The relay closes
  both sockets before returning.

  Returns `{:ok, summary}`. Errors during socket setup return
  `{:error, reason}` without launching sub-processes.

  The message `:simulation_over` to the calling process ends the session at
  once: a simulation's run is over, and nothing more of it may reach a real
  system (`Alternera.Proxy.Interceptors.SimulationHook`).

  ## Options

    * `:drain_timeout_ms` — milliseconds to wait for the second
      direction after the first finishes (default 2000). The relay
      hard-closes both sockets after the timeout.
    * `:c2u_recorder` — `WebSocketFrameRecorder` state to
      use as a passive frame tee for client→upstream traffic. Defaults
      to `nil` (no per-frame recording on this direction).
    * `:u2c_recorder` — same for upstream→client traffic.
    * `:c2u_seed_bytes` / `:u2c_seed_bytes` — bytes ALREADY relayed before
      this call (the carryover coalesced with the 101 handshake) that the
      direction's recorder still has to see, or it starts parsing mid-frame.
      They are fed to the recorder inside the direction process and are not
      forwarded or counted again. Feeding them in the caller instead would
      open a permessage-deflate zlib stream in the wrong process — see
      `WebSocketUpgrade.seed_u2c_carryover/2`.
  """
  @spec relay(socket(), socket(), keyword()) :: {:ok, summary()} | {:error, term()}
  def relay(inbound, upstream, opts \\ []) do
    drain_timeout = Keyword.get(opts, :drain_timeout_ms, @drain_timeout_ms)
    c2u_recorder = Keyword.get(opts, :c2u_recorder)
    u2c_recorder = Keyword.get(opts, :u2c_recorder)
    # The tenant's `websocket_close_on_recording_stop`: end the session when
    # a recorder gives up, instead of relaying the rest unrecorded.
    close_on_stop? = Keyword.get(opts, :close_on_recording_stop, false) == true

    seeds = %{
      c2u: Keyword.get(opts, :c2u_seed_bytes, <<>>),
      u2c: Keyword.get(opts, :u2c_seed_bytes, <<>>)
    }

    started_at = System.monotonic_time(:microsecond)

    with {:ok, %{c2u_pid: c2u_pid, u2c_pid: u2c_pid}} <-
           spawn_directions(
             inbound,
             upstream,
             c2u_recorder,
             u2c_recorder,
             seeds,
             close_on_stop?
           ) do
      summary =
        wait_for_completion(inbound, upstream, c2u_pid, u2c_pid, started_at, drain_timeout)

      close_socket(inbound)
      close_socket(upstream)
      {:ok, summary}
    end
  end

  defp spawn_directions(inbound, upstream, c2u_recorder, u2c_recorder, seeds, close_on_stop?) do
    parent = self()

    # Direction processes inherit the connection's con_id so their logs stay
    # attributable and `touch_tracker_activity/0` can refresh the
    # ConnectionTracker stamp per relayed frame — without it, an ACTIVE
    # WebSocket session looked idle to the stale sweep and was hard-killed
    # 300s after the connection registered.
    con_id = Logger.metadata()[:con_id]
    # The direction processes record frames; a bare `spawn_link` drops
    # `$callers`. A no-op outside the test build (see `Alternera.ScopedEnv`).
    callers = Alternera.ScopedEnv.caller_chain()

    # The seed bytes are fed INSIDE the direction process: the recorder is
    # this process's from here on, and a permessage-deflate recorder opens a
    # process-owned zlib stream the first time it sees a compressed frame.
    c2u_pid =
      spawn_link(fn ->
        Logger.metadata(con_id: con_id)
        Alternera.ScopedEnv.adopt_callers(callers)
        recorder = feed_recorder(c2u_recorder, seeds.c2u)
        run_direction(inbound, upstream, :c2u, parent, recorder, close_on_stop?)
      end)

    u2c_pid =
      spawn_link(fn ->
        Logger.metadata(con_id: con_id)
        Alternera.ScopedEnv.adopt_callers(callers)
        recorder = feed_recorder(u2c_recorder, seeds.u2c)
        run_direction(upstream, inbound, :u2c, parent, recorder, close_on_stop?)
      end)

    with :ok <- give_socket(inbound, c2u_pid),
         :ok <- give_socket(upstream, u2c_pid),
         :ok <- arm_active_once(c2u_pid, inbound),
         :ok <- arm_active_once(u2c_pid, upstream) do
      {:ok, %{c2u_pid: c2u_pid, u2c_pid: u2c_pid}}
    else
      err ->
        Process.unlink(c2u_pid)
        Process.unlink(u2c_pid)
        Process.exit(c2u_pid, :kill)
        Process.exit(u2c_pid, :kill)
        err
    end
  end

  # Transfer socket ownership to the direction process so it receives
  # the active-mode messages. `controlling_process` must be called from
  # the current owner (which is the caller of `relay/3`).
  defp give_socket(sock, pid) do
    case transport(sock) do
      :tcp -> :gen_tcp.controlling_process(sock, pid)
      :tls -> :ssl.controlling_process(sock, pid)
    end
  end

  # Hand a socket back to the relay parent before this direction process exits,
  # so the socket is not auto-closed by the runtime while the opposite direction
  # may still be writing to it (half-close). `controlling_process` may fail if
  # the socket is already fully closed — that's fine, nothing to preserve then.
  defp give_socket_back(sock, parent) do
    case transport(sock) do
      :tcp -> :gen_tcp.controlling_process(sock, parent)
      :tls -> :ssl.controlling_process(sock, parent)
    end
  catch
    _, _ -> :ok
  end

  # The new owner must be the one to call `setopts(active: :once)`.
  # Send the pid a request to do that and wait for ack.
  defp arm_active_once(pid, sock) do
    ref = make_ref()
    send(pid, {:arm_active_once, ref, self(), sock})

    receive do
      {^ref, :ok} -> :ok
      {^ref, {:error, reason}} -> {:error, reason}
    after
      1_000 -> {:error, :arm_timeout}
    end
  end

  defp run_direction(from, to, label, parent, recorder, close_on_stop?) do
    receive do
      {:arm_active_once, ref, sender, ^from} ->
        case set_active_once(from) do
          :ok ->
            send(sender, {ref, :ok})

            # The seed bytes were fed before this point and may already have
            # stopped the recorder.
            if close_on_stop? and recording_stopped?(recorder) do
              end_for_stopped_recording(label, parent, 0, recorder)
            else
              direction_loop(from, to, label, parent, 0, recorder, close_on_stop?)
            end

          {:error, reason} = err ->
            send(sender, {ref, err})
            close_recorder(recorder)
            send(parent, {:direction_done, label, {:setup_failed, reason}, 0})
        end
    after
      2_000 ->
        close_recorder(recorder)
        send(parent, {:direction_done, label, :arm_never_received, 0})
    end
  end

  defp direction_loop(from, to, label, parent, bytes, recorder, close_on_stop?) do
    receive do
      {tag, ^from, data} when tag in [:tcp, :ssl] ->
        touch_tracker_activity()

        case do_send(to, data) do
          :ok ->
            new_bytes = bytes + byte_size(data)
            recorder = feed_recorder(recorder, data)

            if close_on_stop? and recording_stopped?(recorder) do
              end_for_stopped_recording(label, parent, new_bytes, recorder)
            else
              case set_active_once(from) do
                :ok ->
                  direction_loop(from, to, label, parent, new_bytes, recorder, close_on_stop?)

                {:error, _} = err ->
                  close_recorder(recorder)
                  send(parent, {:direction_done, label, {:setopts_failed, err}, new_bytes})
              end
            end

          {:error, reason} ->
            close_recorder(recorder)
            send(parent, {:direction_done, label, {:peer_send_failed, reason}, bytes})
        end

      {closed_tag, ^from} when closed_tag in [:tcp_closed, :ssl_closed] ->
        close_recorder(recorder)
        # Half-close: our SOURCE half-closed (peer sent FIN), but the OTHER
        # direction may still be writing to this very socket's other half (a
        # TCP socket is bidirectional — `from` here is the destination socket
        # for the opposite direction). If we just exited, the runtime would
        # auto-close `from` because we own it, killing the surviving
        # direction's writes. Hand the socket back to the relay parent (which
        # closes both sockets only at the very end) so it stays open.
        give_socket_back(from, parent)
        send(parent, {:direction_done, label, :source_closed, bytes})

      {err_tag, ^from, reason} when err_tag in [:tcp_error, :ssl_error] ->
        close_recorder(recorder)
        send(parent, {:direction_done, label, {:source_error, reason}, bytes})

      :peer_closed ->
        # The other direction has terminated. Report current byte count
        # and exit. Any bytes still in our kernel buffer are lost — the
        # peer can't deliver them because its end of the destination
        # socket is already closed.
        close_recorder(recorder)
        send(parent, {:direction_done, label, :peer_closed, bytes})

      :shutdown ->
        close_recorder(recorder)
        # :shutdown is only sent to the survivor after the peer direction has
        # already finished, so nothing should still be writing to `from` — but
        # hand it back anyway (same pattern as :source_closed above) so an
        # early exit here can never auto-close a socket out from under the
        # parent's final drain/close sequencing.
        give_socket_back(from, parent)
        send(parent, {:direction_done, label, :shutdown, bytes})
    end
  end

  # Refresh the connection's ConnectionTracker stamp (per-second deduplicated
  # in `touch/1`); con_id comes from the Logger metadata copied into each
  # direction process at spawn. No-op without one (unit tests).
  defp touch_tracker_activity do
    case Logger.metadata()[:con_id] do
      nil -> :ok
      conn_id -> ConnectionTracker.touch(conn_id)
    end
  end

  defp recording_stopped?(nil), do: false
  defp recording_stopped?(recorder), do: WebSocketFrameRecorder.stopped?(recorder)

  # The chunk that stopped the recorder has gone to the peer already: the
  # relay copies first and records second. What ends here is everything
  # after it. No Close frame is written, because this process cannot place
  # one between the bytes the other direction is relaying to the same
  # socket; the parent closes both sockets and each peer sees the
  # connection end.
  defp end_for_stopped_recording(label, parent, bytes, recorder) do
    Logger.warning(
      "[WebSocketRelay] recording stopped on #{label}; closing the session " <>
        "(websocket_close_on_recording_stop)"
    )

    close_recorder(recorder)
    send(parent, {:direction_done, label, :recording_stopped, bytes})
  end

  defp feed_recorder(nil, _data), do: nil
  defp feed_recorder(recorder, <<>>), do: recorder

  defp feed_recorder(recorder, data) do
    WebSocketFrameRecorder.feed(recorder, data)
  end

  defp close_recorder(nil), do: :ok

  defp close_recorder(recorder) do
    _ = WebSocketFrameRecorder.close(recorder)
    :ok
  end

  defp wait_for_completion(inbound, upstream, c2u_pid, u2c_pid, started_at, drain_timeout) do
    state = %{
      bytes_c2u: 0,
      bytes_u2c: 0,
      reason_c2u: nil,
      reason_u2c: nil
    }

    state = await_first(state, {c2u_pid, u2c_pid})

    # The first direction finished. How we treat the surviving direction
    # depends on WHY the first one ended:
    #
    #   * Clean source FIN (`:source_closed`) — this is a TCP half-close. The
    #     peer that FIN'd may still RECEIVE data, and the other endpoint may
    #     still SEND. We propagate the FIN to the destination's write half
    #     (so the peer sees end-of-stream) but DO NOT tear the surviving
    #     direction down: it keeps relaying until its own source closes.
    #     Forcing `:peer_closed` here would drop in-flight data the survivor
    #     could still deliver (half-close support, see moduledoc).
    #
    #   * Anything else (error/reset/abort) — the session is no longer viable.
    #     Shut the destination write half and nudge the survivor with
    #     `:peer_closed` so it reports its byte count and exits promptly.
    first_reason = first_done_reason(state)
    half_close? = first_reason == :source_closed

    survivor_pid =
      survivor_after_first(state, half_close?, inbound, upstream, c2u_pid, u2c_pid)

    drain_timeout = if state[:over?], do: 0, else: drain_timeout
    state = if survivor_pid, do: await_second(state, drain_timeout), else: state

    # If the survivor still hasn't reported after the drain window it is blocked
    # in `direction_loop`'s `receive` (its source never FIN'd). Tell it to
    # `:shutdown` so it exits and closes its recorder — otherwise `relay/3`
    # closes both sockets under it and the direction process (plus its recorder
    # state) leaks for the lifetime of the parent, one per lingering-peer session.
    state =
      if survivor_pid && still_running(state) != :both_done do
        send(survivor_pid, :shutdown)
        await_second(state, 500)
      else
        state
      end

    # Log any non-clean terminal reason (each direction once) — TLS/TCP errors
    # and send failures were previously folded silently into `close_reason`,
    # leaving a dead session with zero log trail (project error-logging rule).
    maybe_log_relay_error(state.reason_c2u)
    maybe_log_relay_error(state.reason_u2c)

    %{
      bytes_client_to_upstream: state.bytes_c2u,
      bytes_upstream_to_client: state.bytes_u2c,
      duration_us: System.monotonic_time(:microsecond) - started_at,
      close_reason: derive_close_reason(state)
    }
  end

  # Propagate the first direction's exit to the survivor and return the
  # survivor's pid (nil if both are already done). Half-close (clean source FIN)
  # only shuts the finished direction's destination write half and lets the
  # survivor keep relaying; a non-clean first exit also nudges the survivor with
  # `:peer_closed` so it reports and exits promptly.
  defp survivor_after_first(state, half_close?, inbound, upstream, c2u_pid, u2c_pid) do
    case {still_running(state), half_close?} do
      # Half-close: the FINISHED direction's source FIN'd cleanly. Propagate
      # that FIN to the FINISHED direction's DESTINATION (the opposite socket
      # from the survivor's destination) so the peer sees end-of-stream and a
      # clean WebSocket close handshake actually closes the connection
      # (FR-019j). We do NOT send `:peer_closed`, so the survivor keeps relaying
      # its own in-flight bytes until its source FINs.
      #
      # still_running == :c2u ⇒ u2c finished (upstream FIN'd); u2c wrote to
      # `inbound`, so shut inbound's write half. The survivor c2u writes to
      # `upstream` (untouched), so its in-flight client→upstream bytes keep
      # flowing. `shutdown_write/1` is a true write-only shutdown for both TCP
      # (`:gen_tcp.shutdown(_, :write)`) and TLS (`:ssl.shutdown(_, :write)`).
      {:c2u, true} ->
        shutdown_write(inbound)
        c2u_pid

      # still_running == :u2c ⇒ c2u finished (client FIN'd); c2u wrote to
      # `upstream`, so shut upstream's write half. Survivor u2c writes to
      # `inbound` (untouched).
      {:u2c, true} ->
        shutdown_write(upstream)
        u2c_pid

      # Non-clean first exit (error/reset/abort): tear the survivor down. Shut
      # its destination write half (peer sees FIN) and nudge it with
      # `:peer_closed` so it reports its byte count and exits promptly.
      {:c2u, false} ->
        shutdown_write(upstream)
        send(c2u_pid, :peer_closed)
        c2u_pid

      {:u2c, false} ->
        shutdown_write(inbound)
        send(u2c_pid, :peer_closed)
        u2c_pid

      {:both_done, _} ->
        nil
    end
  end

  defp maybe_log_relay_error({:source_error, reason}),
    do: Logger.warning("[WebSocketRelay] direction source error: #{inspect(reason)}")

  defp maybe_log_relay_error({:peer_send_failed, reason}),
    do: Logger.warning("[WebSocketRelay] peer send failed: #{inspect(reason)}")

  defp maybe_log_relay_error({:setopts_failed, reason}),
    do: Logger.warning("[WebSocketRelay] setopts failed: #{inspect(reason)}")

  defp maybe_log_relay_error({:setup_failed, reason}),
    do: Logger.warning("[WebSocketRelay] direction setup failed: #{inspect(reason)}")

  defp maybe_log_relay_error(:arm_never_received),
    do: Logger.warning("[WebSocketRelay] direction never received its arm message")

  defp maybe_log_relay_error(_clean), do: :ok

  defp await_first(state, {c2u_pid, u2c_pid}) do
    receive do
      {:direction_done, :c2u, reason, bytes} ->
        %{state | reason_c2u: reason, bytes_c2u: bytes}

      {:direction_done, :u2c, reason, bytes} ->
        %{state | reason_u2c: reason, bytes_u2c: bytes}

      :simulation_over ->
        send(c2u_pid, :shutdown)
        send(u2c_pid, :shutdown)
        state |> Map.put(:over?, true) |> await_second(@over_ms) |> await_second(@over_ms)
    end
  end

  defp await_second(state, drain_timeout) do
    receive do
      {:direction_done, :c2u, reason, bytes} ->
        %{state | reason_c2u: reason, bytes_c2u: bytes}

      {:direction_done, :u2c, reason, bytes} ->
        %{state | reason_u2c: reason, bytes_u2c: bytes}
    after
      drain_timeout -> state
    end
  end

  defp still_running(%{reason_c2u: nil}), do: :c2u
  defp still_running(%{reason_u2c: nil}), do: :u2c
  defp still_running(_), do: :both_done

  # The reason reported by whichever direction finished first (the other is
  # still nil at this point).
  defp first_done_reason(%{reason_c2u: nil, reason_u2c: r}), do: r
  defp first_done_reason(%{reason_c2u: r}), do: r

  defp derive_close_reason(%{over?: true}), do: :simulation_over

  # A direction that ended because its recorder stopped names the session's
  # close, whatever the other direction reported while it was torn down.
  defp derive_close_reason(%{reason_c2u: :recording_stopped}), do: :recording_stopped
  defp derive_close_reason(%{reason_u2c: :recording_stopped}), do: :recording_stopped

  defp derive_close_reason(state) do
    cond do
      state.reason_c2u == :source_closed and state.reason_u2c == :source_closed ->
        :half_close

      state.reason_c2u == :source_closed ->
        :client_close

      state.reason_u2c == :source_closed ->
        :upstream_close

      match?({:source_error, _}, state.reason_c2u) or
          match?({:source_error, _}, state.reason_u2c) ->
        :reset

      match?({:peer_send_failed, _}, state.reason_c2u) or
          match?({:peer_send_failed, _}, state.reason_u2c) ->
        :peer_send_failed

      true ->
        :half_close
    end
  end

  # ---- transport-tagged socket I/O ----

  @doc false
  def transport(sock) when is_port(sock), do: :tcp
  def transport(sock) when is_tuple(sock) and elem(sock, 0) == :sslsocket, do: :tls

  defp set_active_once(sock) do
    case transport(sock) do
      :tcp -> :inet.setopts(sock, active: :once)
      :tls -> :ssl.setopts(sock, active: :once)
    end
  end

  defp do_send(sock, data) do
    case transport(sock) do
      :tcp -> :gen_tcp.send(sock, data)
      :tls -> :ssl.send(sock, data)
    end
  end

  defp shutdown_write(sock) do
    case transport(sock) do
      # True write-half shutdown in both cases: the peer sees end-of-stream
      # while the survivor direction keeps reading its own in-flight bytes.
      # `:ssl.shutdown(_, :write)` exists — the old `:ssl.close` fully tore
      # the socket down, dropping the survivor's in-flight wss data.
      :tcp -> :gen_tcp.shutdown(sock, :write)
      :tls -> :ssl.shutdown(sock, :write)
    end
  catch
    _, _ -> :ok
  end

  defp close_socket(sock) do
    case transport(sock) do
      :tcp -> :gen_tcp.close(sock)
      :tls -> :ssl.close(sock)
    end
  catch
    _, _ -> :ok
  end
end
