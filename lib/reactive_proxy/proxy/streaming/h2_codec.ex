defmodule ReactiveProxy.Proxy.Streaming.H2Codec do
  @moduledoc """
  Top-level handler for the streaming HTTP/2 codec (feature 023). Parallel
  to `ReactiveProxy.Proxy.Streaming.H1Codec` for HTTP/1.1.

  Re-anchored from `ReactiveProxy.Proxy.ByteFaithfulH2Forward` (feature 022)
  into the streaming/* namespace. The technical behaviour is unchanged from
  feature 022; this module continues to provide byte-faithful HTTP/2
  forwarding semantics.

  Owns one inbound HTTP/2 connection and its paired upstream HTTP/2
  connection (1:1 mapping per FR-H-026 — no pool). Decodes frames at each
  hop because raw HPACK forwarding is impossible across separate connections,
  but preserves header field set/order/names/values byte-identically, DATA
  payloads byte-identically, and trailers byte-identically. Refuses
  PUSH_PROMISE with REFUSED_STREAM. Drops ALTSVC and ORIGIN frames.

  Three entry points:

    * `:alpn_h2` — H2 negotiated via ALPN inside CONNECT-MITM (most common)
    * `:h2c_prior_knowledge` — cleartext H2, client sends preface immediately
    * `:h2c_upgrade` — HTTP/1.1 → h2c upgrade dance (essentially extinct,
      supported for parity)

  On first mock match or rule mutation, sends GOAWAY with
  `last_stream_id` = highest completed stream and reroutes the triggering
  stream + future streams via parse-reserialize. The connection does not
  return to byte-faithful for its remainder. Per-stream fallback (FR-H-030)
  is a Phase 2.x follow-up.

  Composes:

    * `H2FrameRouter` — incremental frame parsing
    * `H2HpackCodecPair` — per-hop HPACK codec (one pair per side)
    * `H2StreamMap` — bidirectional stream-ID mapping with lifecycle
    * `H2FlowControl` — per-side window bookkeeping

  TODO (T043a — StreamBudget integration): on stream open (HEADERS with
  fresh stream_id) call `StreamBudget.claim_stream/2` and on stream close
  (END_STREAM, RST_STREAM, or peer-initiated reset) call
  `StreamBudget.release_stream/2`. See `streaming/stream_budget.ex`.

  TODO (T044 — InspectionBuffer integration): tee DATA frame payloads to
  the inspection buffer in both directions (inbound HEADERS+DATA → request
  buffer; upstream HEADERS+DATA+trailers → response buffer) so the
  recorder can spill bodies that exceed the inline threshold without
  blocking the byte-faithful forward path. See
  `streaming/inspection_buffer.ex`.

  See `specs/023-streaming-proxy/contracts/h2-codec.md` and
  `specs/022-byte-faithful-http/contracts/internal-modules.md` (legacy
  technical reference).
  """

  require Logger

  alias ReactiveProxy.BodyStorage
  alias ReactiveProxy.Proxy.BodyTee

  alias ReactiveProxy.Proxy.Streaming.{
    H2FrameRouter,
    H2FlowControl,
    H2HpackCodecPair,
    H2StreamMap
  }

  @type entry_point :: :alpn_h2 | :h2c_prior_knowledge | :h2c_upgrade
  @type opts :: [
          tenant_id: Ecto.UUID.t() | nil,
          entry_point: entry_point(),
          inbound_connection_id: term(),
          recording_context: map(),
          client_ip: String.t() | nil
        ]

  defmodule State do
    @moduledoc false
    defstruct [
      :inbound_sock,
      :inbound_transport,
      :upstream_sock,
      :upstream_transport,
      :inbound_router,
      :upstream_router,
      :inbound_codec,
      :upstream_codec,
      :stream_map,
      :inbound_flow,
      :upstream_flow,
      :mode,
      :tenant_id,
      :entry_point,
      :inbound_connection_id,
      :recording_context,
      :start_mono,
      :client_ip,
      # Default forwarding_mode persisted on every recorded exchange for
      # this connection, unless a per-stream override has been set via
      # `mark_completed_as/3`. Defaults to `:byte_faithful` for backwards
      # compatibility with feature 022 callers; the streaming forwarder
      # passes `:streaming` here to satisfy FR-034 on the unified path.
      forwarding_mode_default: :byte_faithful,
      # T044: PathSelector decision for this connection. Carries
      # `inspection_buffer: :allocate | :skip` and `inspection_cap_bytes`,
      # used by `init_request_body_tee/3` to allocate per-stream
      # `InspectionBuffer`s. `nil` when caller bypassed Forwarder.
      streaming_decision: nil,
      bytes_in: 0,
      bytes_out: 0,
      streams_total: 0,
      streams: %{},
      inbound_open?: true,
      upstream_open?: true,
      close_reason: :unknown,
      # Pending header block being accumulated across HEADERS/CONTINUATION
      # frames (RFC 7540 §6.2 forbids interleaving frames between them, so
      # only one direction can have a pending block at a time per stream).
      # Shape: %{stream_id => %{hbf: iodata, end_stream: bool}}
      inbound_pending_headers: %{},
      upstream_pending_headers: %{},
      # Egress max frame size: peer's SETTINGS_MAX_FRAME_SIZE (defaults to
      # 16,384 per RFC 7540 §6.5.2). Updated when SETTINGS arrive.
      inbound_peer_max_frame_size: 16_384,
      upstream_peer_max_frame_size: 16_384
    ]
  end

  defmodule StreamRec do
    @moduledoc false
    defstruct request_headers: [],
              request_body_tee: nil,
              # T044: per-stream InspectionBuffer holding the **decoded** body
              # view for body-matcher rules/mocks. Allocated in
              # `init_request_body_tee/3` when the streaming decision says
              # `inspection_buffer: :allocate` and the request actually has a
              # body. Fed alongside `request_body_tee` from inbound DATA
              # frames; finalized when the inbound DATA arrives with
              # `end_stream: true`. `nil` when no buffer is needed for this
              # stream.
              request_inspection_buffer: nil,
              response_status: nil,
              response_headers: [],
              response_body_tee: nil,
              record_id: nil,
              request_url: nil,
              started_at: nil,
              started_mono: nil,
              forwarding_mode_override: nil,
              # FR-016a: per-stream StreamBudget claim tracking. `true` once
              # ensure_stream/2 successfully claims a slot for this stream id;
              # `false` on legacy/refused streams. Release happens in
              # mark_completed/2 (and in the connection-teardown sweep).
              claimed?: false,
              # Phase B (T044 follow-up): per-stream gating used to defer
              # HEADERS forwarding to upstream until the full request body
              # has been received and run through TestExecutor. Set in
              # `finalize_inbound_headers/4` when the streaming decision is
              # `:allocate` and the request is length-framed within the
              # inspection cap; cleared in `flush_phase_b/2` when the body
              # has been forwarded, or when a mock short-circuits the path.
              phase_b_eligible?: false,
              # Decoded request headers held back from upstream while
              # Phase B accumulates the body (only set when eligible).
              phase_b_request_headers: nil,
              # Wire-byte accumulator for DATA payloads that have been
              # buffered locally but not yet forwarded to upstream.
              # iodata; flushed via `forward_data` on the no-mock path.
              phase_b_buffered_data: [],
              # Phase B (H2) over-cap partial-flush: set true after the
              # `dispatch_phase_b_over_cap/2` branch has run for this
              # stream, so subsequent DATA frames don't repeatedly invoke
              # `TestExecutor.execute/2` once the matcher buffer has gone
              # `:over_cap`. Reset to default on stream completion.
              phase_b_over_cap_dispatched?: false,
              # Set after a mid-stream mock dispatch on over-cap. The
              # inbound peer is still streaming request DATA frames at
              # that point; subsequent DATA on this stream is dropped
              # (window replenished) until the connection drains.
              phase_b_canceled?: false
  end

  @spec handle_connection(
          inbound_socket :: :gen_tcp.socket() | :ssl.sslsocket(),
          upstream_socket :: :gen_tcp.socket() | :ssl.sslsocket(),
          opts()
        ) :: {:ok, summary :: map()} | {:error, term()}
  def handle_connection(inbound_socket, upstream_socket, opts) do
    do_handle(inbound_socket, upstream_socket, opts, _prefix = <<>>)
  end

  @spec handle_upgrade_takeover(
          inbound_socket :: :gen_tcp.socket() | :ssl.sslsocket(),
          upstream_socket :: :gen_tcp.socket() | :ssl.sslsocket(),
          prefix_bytes :: binary(),
          opts()
        ) :: {:ok, summary :: map()} | {:error, term()}
  def handle_upgrade_takeover(inbound_socket, upstream_socket, prefix_bytes, opts) do
    do_handle(inbound_socket, upstream_socket, opts, prefix_bytes)
  end

  ## ── core loop ─────────────────────────────────────────────────────────

  defp do_handle(inbound, upstream, opts, prefix) do
    state = init_state(inbound, upstream, opts)

    emit_start(state)

    state =
      try do
        # Per RFC 7540 §3.5, the server's first frame on the connection MUST
        # be a SETTINGS frame. Send it before processing any client frames so
        # that the inbound peer sees server SETTINGS before any ACKs we send
        # for the client's SETTINGS.
        send_initial_server_settings(state)

        # Replay any prefix bytes the caller already read (e.g. h2c_upgrade
        # hand-off). The prefix typically contains the client's SETTINGS,
        # WINDOW_UPDATE, and first HEADERS frame; the inbound handlers will
        # ACK SETTINGS, apply WINDOW_UPDATE, and forward HEADERS to upstream.
        state = if prefix == <<>>, do: state, else: feed_inbound(state, prefix)

        state =
          case activate(state.inbound_sock, state.inbound_transport) do
            :ok ->
              state

            err ->
              Logger.warning("[ByteFaithfulH2Forward] inbound activate err: #{inspect(err)}")
              %{state | inbound_open?: false, close_reason: state.close_reason || :inbound_closed}
          end

        state =
          case activate(state.upstream_sock, state.upstream_transport) do
            :ok ->
              state

            err ->
              Logger.warning("[ByteFaithfulH2Forward] upstream activate err: #{inspect(err)}")

              %{
                state
                | upstream_open?: false,
                  close_reason: state.close_reason || :upstream_closed
              }
          end

        Logger.debug(
          "[ByteFaithfulH2Forward] entering loop bytes_in=#{state.bytes_in} " <>
            "bytes_out=#{state.bytes_out} streams=#{state.streams_total} " <>
            "inbound_transport=#{state.inbound_transport} upstream_transport=#{state.upstream_transport}"
        )

        loop(state)
      catch
        kind, reason ->
          stack = __STACKTRACE__

          Logger.error(
            "[ByteFaithfulH2Forward] terminating: #{Exception.format(kind, reason, stack)}"
          )

          %{state | close_reason: {kind, reason}}
      end

    # Safety net: any stream that didn't reach mark_completed/2 (crash,
    # connection drop, idle timeout) may have an open file-mode BodyTee.
    # Discard them so we don't leak partial files on disk. mark_completed/2
    # already finalized happy-path streams, so this is a no-op for those —
    # discard/1 on a memory-mode or already-finalized tee is harmless.
    discard_open_body_tees(state)

    # FR-016a: release any StreamBudget claims still held by streams that
    # didn't reach mark_completed/2. Idempotent against streams that did
    # complete (their claimed? was already cleared).
    sweep_claimed_streams(state)

    emit_stop(state)
    {:ok, summary(state)}
  end

  defp init_state(inbound, upstream, opts) do
    %State{
      inbound_sock: inbound,
      inbound_transport: socket_transport(inbound),
      upstream_sock: upstream,
      upstream_transport: socket_transport(upstream),
      inbound_router: H2FrameRouter.new(),
      upstream_router: H2FrameRouter.new(),
      inbound_codec: H2HpackCodecPair.new(4096, 4096),
      upstream_codec: H2HpackCodecPair.new(4096, 4096),
      stream_map: H2StreamMap.new(),
      inbound_flow: H2FlowControl.new(65_535),
      upstream_flow: H2FlowControl.new(65_535),
      mode: :byte_faithful,
      tenant_id: Keyword.get(opts, :tenant_id),
      entry_point: Keyword.fetch!(opts, :entry_point),
      inbound_connection_id: Keyword.get(opts, :inbound_connection_id),
      recording_context: Keyword.get(opts, :recording_context, %{}),
      client_ip: Keyword.get(opts, :client_ip),
      start_mono: System.monotonic_time(:microsecond),
      forwarding_mode_default: Keyword.get(opts, :forwarding_mode, :byte_faithful),
      streaming_decision: Keyword.get(opts, :streaming_decision)
    }
  end

  defp loop(%State{inbound_open?: false, upstream_open?: false} = state),
    do: %{state | close_reason: state.close_reason || :both_closed}

  defp loop(state) do
    receive do
      {:tcp, sock, data} when sock == state.inbound_sock ->
        state = feed_inbound(state, data)
        :ok = re_arm(state.inbound_sock, state.inbound_transport)
        loop(state)

      {:tcp, sock, data} when sock == state.upstream_sock ->
        state = feed_upstream(state, data)
        :ok = re_arm(state.upstream_sock, state.upstream_transport)
        loop(state)

      {:ssl, sock, data} when sock == state.inbound_sock ->
        state = feed_inbound(state, data)
        :ok = re_arm(state.inbound_sock, state.inbound_transport)
        loop(state)

      {:ssl, sock, data} when sock == state.upstream_sock ->
        state = feed_upstream(state, data)
        :ok = re_arm(state.upstream_sock, state.upstream_transport)
        loop(state)

      {:tcp_closed, sock} when sock == state.inbound_sock ->
        loop(%{state | inbound_open?: false, close_reason: :inbound_closed})

      {:tcp_closed, sock} when sock == state.upstream_sock ->
        loop(%{state | upstream_open?: false, close_reason: :upstream_closed})

      {:ssl_closed, sock} when sock == state.inbound_sock ->
        loop(%{state | inbound_open?: false, close_reason: :inbound_closed})

      {:ssl_closed, sock} when sock == state.upstream_sock ->
        loop(%{state | upstream_open?: false, close_reason: :upstream_closed})

      {:tcp_error, sock, reason} when sock == state.inbound_sock ->
        loop(%{state | inbound_open?: false, close_reason: {:inbound_error, reason}})

      {:tcp_error, sock, reason} when sock == state.upstream_sock ->
        loop(%{state | upstream_open?: false, close_reason: {:upstream_error, reason}})

      {:ssl_error, sock, reason} when sock == state.inbound_sock ->
        loop(%{state | inbound_open?: false, close_reason: {:inbound_error, reason}})

      {:ssl_error, sock, reason} when sock == state.upstream_sock ->
        loop(%{state | upstream_open?: false, close_reason: {:upstream_error, reason}})
    after
      idle_timeout_ms() ->
        Logger.warning(
          "[ByteFaithfulH2Forward] idle timeout — no messages for #{idle_timeout_ms()}ms"
        )

        %{state | close_reason: :idle_timeout}
    end
  end

  # Configurable idle timeout (default 30s). Set via:
  #   config :reactive_proxy, :byte_faithful_h2_idle_timeout_ms, 60_000
  defp idle_timeout_ms do
    Application.get_env(:reactive_proxy, :byte_faithful_h2_idle_timeout_ms, 30_000)
  end

  ## ── frame handling ────────────────────────────────────────────────────

  defp feed_inbound(state, data) do
    state = %{state | bytes_in: state.bytes_in + byte_size(data)}

    case H2FrameRouter.feed(state.inbound_router, data) do
      {:ok, frames, router} ->
        Logger.debug(fn ->
          "[ByteFaithfulH2Forward] feed_inbound parsed #{length(frames)} frames: " <>
            inspect(Enum.map(frames, fn f -> elem(f, 0) end))
        end)

        state = %{state | inbound_router: router}
        Enum.reduce(frames, state, &handle_inbound_frame/2)

      {:error, reason} ->
        Logger.warning("[ByteFaithfulH2Forward] inbound parse error: #{inspect(reason)}")

        # Symmetric fail-fast: when inbound framing breaks, we can't
        # forward more frames upstream and can't deliver responses
        # downstream — close both so the codec exits promptly rather
        # than parking until the 30s idle timeout.
        %{
          state
          | close_reason: {:inbound_parse_error, reason},
            inbound_open?: false,
            upstream_open?: false
        }
    end
  end

  defp feed_upstream(state, data) do
    state = %{state | bytes_out: state.bytes_out + byte_size(data)}

    case H2FrameRouter.feed(state.upstream_router, data) do
      {:ok, frames, router} ->
        state = %{state | upstream_router: router}
        Enum.reduce(frames, state, &handle_upstream_frame/2)

      {:error, reason} ->
        Logger.warning("[ByteFaithfulH2Forward] upstream parse error: #{inspect(reason)}")

        # Fail fast: when upstream's framing breaks, the codec can never
        # forward responses to inbound. Sitting in the loop until inbound
        # idles out (30s) lets the inbound peer hang on every in-flight
        # stream, which under load makes Mint clients open a fresh
        # connection per stuck request and amplifies inbound fan-out into
        # a self-reinforcing loop. Mark BOTH sides closed so `loop/1`
        # terminates and the inbound socket is shut down promptly.
        %{
          state
          | close_reason: {:upstream_parse_error, reason},
            upstream_open?: false,
            inbound_open?: false
        }
    end
  end

  # ── inbound (client → upstream) frame handlers ─────────────────────────

  defp handle_inbound_frame({:settings, true, []}, state), do: state

  defp handle_inbound_frame({:settings, false, params}, state) do
    settings_map = Map.new(params)

    state = %{
      state
      | inbound_codec: H2HpackCodecPair.apply_settings(state.inbound_codec, settings_map),
        inbound_flow: H2FlowControl.apply_settings(state.inbound_flow, settings_map),
        inbound_peer_max_frame_size:
          Map.get(settings_map, :max_frame_size, state.inbound_peer_max_frame_size)
    }

    # ACK to client.
    write(state, :inbound, build_frame(0x4, 0x1, 0, <<>>))
    state
  end

  # WINDOW_UPDATE from the inbound peer increments OUR send window TO inbound,
  # i.e. how much DATA the proxy may push toward the browser. It is per-hop
  # state (not forwarded to upstream); the proxy's recv window with upstream
  # is managed separately via eager WINDOW_UPDATEs we emit when we consume
  # upstream DATA (see handle_upstream_frame({:data, ...})).
  defp handle_inbound_frame({:window_update, stream_id, increment}, state) do
    case H2FlowControl.apply_window_update(state.inbound_flow, stream_id, increment) do
      {:ok, fc} -> %{state | inbound_flow: fc}
      {:error, _} -> state
    end
  end

  defp handle_inbound_frame({:ping, false, payload}, state) do
    # Respond locally with ACK.
    write(state, :inbound, build_frame(0x6, 0x1, 0, payload))
    state
  end

  defp handle_inbound_frame({:ping, true, _payload}, state), do: state

  defp handle_inbound_frame({:goaway, _last, _err, _debug}, state) do
    %{state | mode: :draining}
  end

  defp handle_inbound_frame(
         {:headers, stream_id, _end_stream, _end_headers, _hbf},
         %State{mode: :draining} = state
       ) do
    # FR-H-013a: once GOAWAY has been sent, refuse any new streams that
    # exceed last_stream_id. Stream IDs ≤ last_stream_id may still be
    # in flight (no-op — they continue via the normal path); strictly
    # higher IDs are rejected with REFUSED_STREAM so the client knows
    # to retry on a fresh connection.
    last_id = H2StreamMap.last_completed_inbound_id(state.stream_map)

    if stream_id > last_id do
      write(state, :inbound, build_frame(0x3, 0x0, stream_id, <<refused_stream_code()::32>>))
    end

    state
  end

  defp handle_inbound_frame({:headers, stream_id, end_stream, end_headers, hbf}, state) do
    case ensure_stream(state, stream_id) do
      {:refused, state} ->
        # FR-016a: StreamBudget claim refused. Emit RST_STREAM(REFUSED_STREAM)
        # but the HPACK header block must still be advanced through the
        # decoder — RFC 7541 §2.2 requires every received block to be
        # processed in order to keep the per-connection dynamic table in
        # sync with the sender's encoder, even if the stream is rejected.
        # Skipping the decode here desyncs the decoder and every subsequent
        # HEADERS on this connection fails with `index_not_found`.
        write(state, :inbound, build_frame(0x3, 0x0, stream_id, <<refused_stream_code()::32>>))

        if end_headers do
          decode_and_discard_inbound_hbf(state, hbf)
        else
          pending = %{hbf: [hbf], end_stream: end_stream, refused?: true}

          %{
            state
            | inbound_pending_headers: Map.put(state.inbound_pending_headers, stream_id, pending)
          }
        end

      {:ok, state, _upstream_id} ->
        if end_headers do
          finalize_inbound_headers(state, stream_id, end_stream, hbf)
        else
          # Buffer until CONTINUATION with END_HEADERS arrives. Per RFC 7540
          # §6.2, no other frames may be interleaved on this connection.
          pending = %{hbf: [hbf], end_stream: end_stream, refused?: false}

          %{
            state
            | inbound_pending_headers: Map.put(state.inbound_pending_headers, stream_id, pending)
          }
        end
    end
  end

  defp handle_inbound_frame({:continuation, stream_id, end_headers, hbf}, state) do
    case Map.fetch(state.inbound_pending_headers, stream_id) do
      {:ok, pending} ->
        new_pending = %{pending | hbf: [pending.hbf, hbf]}

        if end_headers do
          state = %{
            state
            | inbound_pending_headers: Map.delete(state.inbound_pending_headers, stream_id)
          }

          full_hbf = IO.iodata_to_binary(new_pending.hbf)

          if Map.get(new_pending, :refused?, false) do
            # Stream was refused at HEADERS arrival — RST has been emitted,
            # but we still need to advance the HPACK decoder dynamic table
            # to stay in sync with the sender (see refused-branch comment
            # above).
            decode_and_discard_inbound_hbf(state, full_hbf)
          else
            finalize_inbound_headers(state, stream_id, new_pending.end_stream, full_hbf)
          end
        else
          %{
            state
            | inbound_pending_headers:
                Map.put(state.inbound_pending_headers, stream_id, new_pending)
          }
        end

      :error ->
        # Stray CONTINUATION with no preceding HEADERS — RFC 7540 §6.10
        # treats this as a connection error. Log and drop.
        Logger.warning("[ByteFaithfulH2Forward] stray CONTINUATION on stream #{stream_id}")
        state
    end
  end

  # Decode an inbound HPACK block and update the connection's decoder state,
  # discarding the resulting headers. Used when a stream has been refused
  # but RFC 7541 §2.2 still requires us to process the block to keep the
  # decoder's dynamic table in sync with the sender's encoder. A decode
  # failure here (already a desynced state) is logged but not surfaced —
  # the connection will continue to fail subsequent HEADERS frames anyway.
  defp decode_and_discard_inbound_hbf(state, full_hbf) do
    case H2HpackCodecPair.decode(state.inbound_codec, full_hbf) do
      {:ok, _headers, decoder_after} ->
        %{state | inbound_codec: decoder_after}

      {:error, reason} ->
        Logger.warning(
          "[ByteFaithfulH2Forward] inbound HPACK decode error on refused stream: #{inspect(reason)}"
        )

        state
    end
  end

  defp handle_inbound_frame({:data, stream_id, end_stream, payload}, state) do
    cond do
      phase_b_canceled_stream?(state, stream_id) ->
        # Mid-stream mock fired on over-cap; the inbound peer is still
        # sending request DATA. Replenish the recv window and discard
        # the payload — the stream is already "complete" from our side.
        replenish_recv_window(state, :inbound, stream_id, byte_size(payload))
        state

      true ->
        forward_inbound_data(state, stream_id, end_stream, payload)
    end
  end

  defp forward_inbound_data(state, stream_id, end_stream, payload) do
    case H2StreamMap.to_upstream(state.stream_map, stream_id) do
      {:ok, upstream_id} ->
        if phase_b_stream?(state, stream_id) do
          # Phase B: HEADERS were withheld from upstream. Buffer DATA
          # locally; on end_stream run TestExecutor → mock or flush.
          # `accumulate_request_data` continues to feed the inspection
          # buffer + body tee just like the non-Phase-B path; the only
          # difference is that we don't `forward_data` to upstream.
          replenish_recv_window(state, :inbound, stream_id, byte_size(payload))

          state =
            update_stream_rec(state, stream_id, fn rec ->
              %{rec | phase_b_buffered_data: [rec.phase_b_buffered_data, payload]}
            end)

          state = accumulate_request_data(state, stream_id, payload)

          cond do
            # Over-cap dispatch wins over end_stream when both fire on
            # the same DATA frame. `flush_phase_b/2` and the mock branch
            # both honor end_stream by sending all buffered DATA with
            # end_stream:true to upstream (or by serving the mock and
            # marking the stream canceled, after which no further inbound
            # frames matter for this stream).
            phase_b_over_cap_dispatch_due?(state, stream_id) ->
              dispatch_phase_b_over_cap(state, stream_id)

            end_stream ->
              dispatch_phase_b_end_stream(state, stream_id)

            true ->
              state
          end
        else
          forward_data(
            state,
            :upstream,
            upstream_id,
            end_stream,
            payload,
            state.upstream_peer_max_frame_size
          )

          # Eagerly refill our recv window with the inbound peer for both the
          # connection and this stream. Without this the inbound side stalls
          # at 64 KB on large uploads (RFC default initial window).
          replenish_recv_window(state, :inbound, stream_id, byte_size(payload))

          state = accumulate_request_data(state, stream_id, payload)

          # T044: finalize the inspection buffer on end-of-request. Phase A:
          # decoded view is fired through telemetry and discarded; Phase B
          # handles re-evaluation on eligible streams via the branch above.
          if end_stream do
            finalize_request_inspection_buffer(state, stream_id)
          else
            state
          end
        end

      :error ->
        Logger.warning("[ByteFaithfulH2Forward] DATA on unknown stream #{stream_id}")
        state
    end
  end

  defp handle_inbound_frame({:rst_stream, stream_id, error_code}, state) do
    case H2StreamMap.to_upstream(state.stream_map, stream_id) do
      {:ok, upstream_id} ->
        write(state, :upstream, build_frame(0x3, 0x0, upstream_id, <<error_code::32>>))
        state

      :error ->
        state
    end
  end

  defp handle_inbound_frame({:priority_update, _stream_id, _priority}, state), do: state
  defp handle_inbound_frame(_other, state), do: state

  # ── upstream (server → client) frame handlers ──────────────────────────

  defp handle_upstream_frame({:settings, true, []}, state), do: state

  defp handle_upstream_frame({:settings, false, params}, state) do
    settings_map = Map.new(params)

    state = %{
      state
      | upstream_codec: H2HpackCodecPair.apply_settings(state.upstream_codec, settings_map),
        upstream_flow: H2FlowControl.apply_settings(state.upstream_flow, settings_map),
        upstream_peer_max_frame_size:
          Map.get(settings_map, :max_frame_size, state.upstream_peer_max_frame_size)
    }

    write(state, :upstream, build_frame(0x4, 0x1, 0, <<>>))
    state
  end

  defp handle_upstream_frame({:window_update, stream_id, increment}, state) do
    case H2FlowControl.apply_window_update(state.upstream_flow, stream_id, increment) do
      {:ok, fc} -> %{state | upstream_flow: fc}
      {:error, _} -> state
    end
  end

  defp handle_upstream_frame({:ping, false, payload}, state) do
    write(state, :upstream, build_frame(0x6, 0x1, 0, payload))
    state
  end

  defp handle_upstream_frame({:ping, true, _payload}, state), do: state

  defp handle_upstream_frame({:goaway, _last, _err, _debug}, state) do
    %{state | mode: :draining}
  end

  defp handle_upstream_frame({:push_promise, stream_id, promised_id, _block}, state) do
    # Refuse server push per FR-H-008.
    write(
      state,
      :upstream,
      build_frame(0x3, 0x0, promised_id, <<refused_stream_code()::32>>)
    )

    _ = stream_id
    state
  end

  defp handle_upstream_frame({:headers, upstream_stream_id, end_stream, end_headers, hbf}, state) do
    if end_headers do
      finalize_upstream_headers(state, upstream_stream_id, end_stream, hbf)
    else
      pending = %{hbf: [hbf], end_stream: end_stream}

      %{
        state
        | upstream_pending_headers:
            Map.put(state.upstream_pending_headers, upstream_stream_id, pending)
      }
    end
  end

  defp handle_upstream_frame({:continuation, upstream_id, end_headers, hbf}, state) do
    case Map.fetch(state.upstream_pending_headers, upstream_id) do
      {:ok, pending} ->
        new_pending = %{pending | hbf: [pending.hbf, hbf]}

        if end_headers do
          state = %{
            state
            | upstream_pending_headers: Map.delete(state.upstream_pending_headers, upstream_id)
          }

          full_hbf = IO.iodata_to_binary(new_pending.hbf)
          finalize_upstream_headers(state, upstream_id, new_pending.end_stream, full_hbf)
        else
          %{
            state
            | upstream_pending_headers:
                Map.put(state.upstream_pending_headers, upstream_id, new_pending)
          }
        end

      :error ->
        Logger.warning(
          "[ByteFaithfulH2Forward] stray upstream CONTINUATION on stream #{upstream_id}"
        )

        state
    end
  end

  defp handle_upstream_frame({:data, upstream_id, end_stream, payload}, state) do
    case H2StreamMap.to_inbound(state.stream_map, upstream_id) do
      {:ok, inbound_id} ->
        forward_data(
          state,
          :inbound,
          inbound_id,
          end_stream,
          payload,
          state.inbound_peer_max_frame_size
        )

        # Eagerly refill our recv window with the upstream peer. Without
        # this, large responses (e.g. JS bundles) stall at 64 KB because
        # upstream's send window never reopens.
        replenish_recv_window(state, :upstream, upstream_id, byte_size(payload))

        state = accumulate_response_data(state, inbound_id, payload)

        if end_stream do
          mark_completed(state, inbound_id)
        else
          state
        end

      :error ->
        state
    end
  end

  defp handle_upstream_frame({:rst_stream, upstream_id, error_code}, state) do
    case H2StreamMap.to_inbound(state.stream_map, upstream_id) do
      {:ok, inbound_id} ->
        write(state, :inbound, build_frame(0x3, 0x0, inbound_id, <<error_code::32>>))
        mark_completed(state, inbound_id)

      :error ->
        state
    end
  end

  # ALTSVC and ORIGIN frames: drop silently per FR-H-011.
  defp handle_upstream_frame({:altsvc, _stream_id, _payload}, state), do: state
  defp handle_upstream_frame({:origin, _payload}, state), do: state
  defp handle_upstream_frame({:priority_update, _stream_id, _priority}, state), do: state
  defp handle_upstream_frame(_other, state), do: state

  ## ── header / data forwarding helpers ──────────────────────────────────

  # Decode the (possibly accumulated) inbound header block and forward.
  defp finalize_inbound_headers(state, stream_id, end_stream, full_hbf) do
    {:ok, upstream_id} = H2StreamMap.to_upstream(state.stream_map, stream_id)

    case H2HpackCodecPair.decode(state.inbound_codec, full_hbf) do
      {:ok, headers, decoder_after} ->
        state = %{state | inbound_codec: decoder_after}

        state =
          update_stream_rec(
            state,
            stream_id,
            &%{&1 | request_headers: &1.request_headers ++ headers}
          )

        # Initialize the request body tee. URL + content-type are now known;
        # tenant's `save_large_payload_to_file_domains` decides whether
        # overflow spills to disk or truncates. This must happen BEFORE any
        # DATA frame for this stream arrives — RFC 7540 §6.2 forbids
        # interleaving so HEADERS finish first.
        #
        # `end_stream` controls whether we allocate an `InspectionBuffer`:
        # `end_stream: true` on HEADERS means there's no body, so allocating
        # would just produce a noisy `:skipped` telemetry on release.
        state = init_request_body_tee(state, stream_id, end_stream, headers)

        # FR-H-013: rule/mock check per stream. On :mock or :transformed,
        # send GOAWAY and switch to :draining; the trigger stream gets the
        # mock response (or RST_STREAM if a transform we can't apply).
        case check_rules_for_stream(state, headers) do
          :unchanged ->
            dispatch_after_inbound_headers(state, stream_id, upstream_id, end_stream, headers)

          {:mock, mock} ->
            trigger_fallback_with_mock(state, stream_id, mock)

          {:transformed, _} ->
            trigger_fallback_with_rst(state, stream_id, :rule_mutation)
        end

      {:error, reason} ->
        Logger.warning("[ByteFaithfulH2Forward] inbound HPACK decode error: #{inspect(reason)}")
        state
    end
  end

  defp finalize_upstream_headers(state, upstream_stream_id, end_stream, full_hbf) do
    case H2StreamMap.to_inbound(state.stream_map, upstream_stream_id) do
      {:ok, inbound_id} ->
        case H2HpackCodecPair.decode(state.upstream_codec, full_hbf) do
          {:ok, headers, decoder_after} ->
            state = %{state | upstream_codec: decoder_after}

            state =
              update_stream_rec(state, inbound_id, fn rec ->
                %{
                  rec
                  | response_headers: rec.response_headers ++ headers,
                    response_status: rec.response_status || extract_status(headers)
                }
              end)

            # Initialize response body tee with the response's content-type
            # so the on-disk file (if we spill) gets the correct extension.
            state = init_response_body_tee(state, inbound_id, headers)

            {:ok, reblock, encoder_after} = H2HpackCodecPair.encode(state.inbound_codec, headers)
            state = %{state | inbound_codec: encoder_after}

            emit_header_frames(
              state,
              :inbound,
              inbound_id,
              end_stream,
              reblock,
              state.inbound_peer_max_frame_size
            )

            state

          {:error, _} ->
            state
        end

      :error ->
        state
    end
  end

  defp forward_headers_to_upstream(state, upstream_id, end_stream, headers) do
    {:ok, reblock, encoder_after} = H2HpackCodecPair.encode(state.upstream_codec, headers)
    state = %{state | upstream_codec: encoder_after}

    emit_header_frames(
      state,
      :upstream,
      upstream_id,
      end_stream,
      reblock,
      state.upstream_peer_max_frame_size
    )

    state
  end

  ## ── Phase B dispatch (T044 follow-up) ─────────────────────────────────

  # Per-stream entry point taken after the rule engine returns `:unchanged`.
  # Three outcomes:
  #
  #   * Phase B eligible (body matcher could fire AND request is length-framed
  #     within `body_inspect_max_bytes`): defer HEADERS forwarding; the DATA
  #     handler will accumulate and run TestExecutor on end_stream.
  #
  #   * end_stream:true on HEADERS (no body): run TestExecutor with empty body
  #     immediately. On match: serve the mock and short-circuit. Otherwise:
  #     forward HEADERS as today.
  #
  #   * Has a body but ineligible (chunked, over-cap, no content-length): run
  #     TestExecutor with empty body — body matchers won't fire but URL/header
  #     matchers still can short-circuit a mock before HEADERS leave for
  #     upstream. Otherwise: forward HEADERS as today.
  defp dispatch_after_inbound_headers(state, stream_id, upstream_id, end_stream, headers) do
    cond do
      not end_stream and phase_b_eligible?(state, stream_id, headers) ->
        defer_for_phase_b(state, stream_id, headers)

      true ->
        case run_test_executor(state, headers, <<>>) do
          {:mock, mock_response} ->
            test_response =
              ReactiveProxy.Testing.TestExecutor.create_response(mock_response)

            trigger_fallback_with_mock(state, stream_id, response_to_mock_payload(test_response))

          _ ->
            forward_headers_to_upstream(state, upstream_id, end_stream, headers)
        end
    end
  end

  # Phase B eligibility (v1, length-framed only):
  #
  #   * Streaming decision says `inspection_buffer: :allocate` (i.e. the
  #     tenant has at least one body-matcher rule or test, set by
  #     `TenantFlags.refresh_for_tenant/1`).
  #   * The request carries a `content-length` header.
  #   * The advertised length is within `inspection_cap_bytes` (default
  #     1 MiB).
  #
  # All other shapes — chunked-equivalent (no content-length), oversized
  # bodies — fall through to the current immediate-forward behavior. Body
  # matchers won't fire for those in v1, mirroring the H1 Phase B limits.
  defp phase_b_stream?(state, stream_id) do
    case Map.fetch(state.streams, stream_id) do
      {:ok, %StreamRec{phase_b_eligible?: true}} -> true
      _ -> false
    end
  end

  defp phase_b_eligible?(state, stream_id, headers) do
    decision =
      case state.streaming_decision do
        %{} = d -> d
        _ -> %{}
      end

    if Map.get(decision, :inspection_buffer) != :allocate do
      false
    else
      cap = Map.get(decision, :inspection_cap_bytes) || 1_048_576
      regular = Enum.reject(headers, fn {k, _} -> String.starts_with?(k, ":") end)

      case content_length_header(regular) do
        {:ok, n} when n >= 0 and n <= cap ->
          # Re-check: the inspection buffer must actually have been allocated
          # for this stream (i.e. body present + decision said allocate).
          # `init_request_body_tee/4` already gated on end_stream:false, so
          # this is just a defensive sanity check.
          case Map.fetch(state.streams, stream_id) do
            {:ok, %StreamRec{request_inspection_buffer: ib}} when not is_nil(ib) -> true
            _ -> false
          end

        _ ->
          false
      end
    end
  end

  defp content_length_header(regular) do
    case header_value(regular, "content-length") do
      nil ->
        :no_content_length

      v when is_binary(v) ->
        case Integer.parse(String.trim(v)) do
          {n, ""} -> {:ok, n}
          _ -> :invalid
        end
    end
  end

  # Mark the stream eligible and stash headers; HEADERS frame is NOT sent
  # to upstream. `accumulate_request_data/3` will continue to feed the
  # inspection buffer + body tee from inbound DATA frames as today; the
  # DATA handler in `handle_inbound_frame/2` skips `forward_data` and
  # appends payloads to `phase_b_buffered_data` until end_stream.
  defp defer_for_phase_b(state, stream_id, headers) do
    update_stream_rec(state, stream_id, fn rec ->
      %{
        rec
        | phase_b_eligible?: true,
          phase_b_request_headers: headers,
          phase_b_buffered_data: []
      }
    end)
  end

  # Called from the DATA handler when end_stream arrives on a Phase B
  # eligible stream. Completes the inspection buffer to obtain the decoded
  # view, runs TestExecutor with the body, and either serves a mock (no
  # upstream contact) or flushes HEADERS + buffered DATA to upstream.
  defp dispatch_phase_b_end_stream(state, stream_id) do
    case Map.fetch(state.streams, stream_id) do
      {:ok, %StreamRec{phase_b_eligible?: true} = rec} ->
        {body_for_matchers, state} = complete_phase_b_inspection(state, stream_id, rec)
        headers = rec.phase_b_request_headers || rec.request_headers

        case run_test_executor(state, headers, body_for_matchers) do
          {:mock, mock_response} ->
            test_response =
              ReactiveProxy.Testing.TestExecutor.create_response(mock_response)

            trigger_fallback_with_mock(state, stream_id, response_to_mock_payload(test_response))

          _ ->
            flush_phase_b(state, stream_id)
        end

      _ ->
        state
    end
  end

  defp phase_b_canceled_stream?(state, stream_id) do
    case Map.fetch(state.streams, stream_id) do
      {:ok, %StreamRec{phase_b_canceled?: true}} -> true
      _ -> false
    end
  end

  # The IB transitions to `:over_cap` when the decoded body exceeds the
  # inspection cap. The phase_b_eligible? gate already filters bodies
  # whose advertised content-length is over cap, so this only fires for
  # compressed bodies whose decompressed size exceeds the cap mid-stream
  # (or for malformed clients that lie about content-length). Once
  # dispatched, the flag suppresses repeated TestExecutor calls on every
  # subsequent DATA frame for the same stream.
  defp phase_b_over_cap_dispatch_due?(state, stream_id) do
    case Map.fetch(state.streams, stream_id) do
      {:ok,
       %StreamRec{
         phase_b_eligible?: true,
         phase_b_over_cap_dispatched?: false,
         request_inspection_buffer: %{state: :over_cap}
       }} ->
        true

      _ ->
        false
    end
  end

  # Mid-stream over-cap dispatch (analogue of H1 step 5). The decoded
  # request body has exceeded the inspection cap, so body matchers can't
  # run — but URL/header-only mocks still get a chance via TestExecutor
  # with `body=<<>>`. On match, serve the mock now (mid-stream),
  # finalize the inspection buffer to fire `:skipped` once, mark the
  # stream canceled so subsequent inbound DATA is replenished+discarded,
  # and trigger the standard mock-fallback (GOAWAY + serve). On no
  # match, fall through to `flush_phase_b/2` — the buffered HEADERS +
  # DATA leave for upstream now and `phase_b_eligible?` is cleared,
  # so subsequent DATA frames forward directly via the non-phase-B
  # branch and the IB is finalized as `:skipped` at end_stream.
  defp dispatch_phase_b_over_cap(state, stream_id) do
    state =
      update_stream_rec(state, stream_id, fn rec ->
        %{rec | phase_b_over_cap_dispatched?: true}
      end)

    case Map.fetch(state.streams, stream_id) do
      {:ok, %StreamRec{phase_b_eligible?: true} = rec} ->
        headers = rec.phase_b_request_headers || rec.request_headers

        case run_test_executor(state, headers, <<>>) do
          {:mock, mock_response} ->
            emit_phase_b_over_cap_dispatched(state, stream_id, :mock)

            test_response =
              ReactiveProxy.Testing.TestExecutor.create_response(mock_response)

            state = finalize_phase_b_inspection_for_skip(state, stream_id)

            state =
              update_stream_rec(state, stream_id, fn r ->
                %{r | phase_b_canceled?: true, phase_b_buffered_data: []}
              end)

            trigger_fallback_with_mock(
              state,
              stream_id,
              response_to_mock_payload(test_response)
            )

          _ ->
            emit_phase_b_over_cap_dispatched(state, stream_id, :flush)
            # If over_cap fires on the same DATA frame that carries
            # end_stream, no subsequent frame will run the non-phase-B
            # `finalize_request_inspection_buffer/2` path. Finalize
            # inline so `:skipped` telemetry always fires once.
            state = finalize_phase_b_inspection_for_skip(state, stream_id)
            flush_phase_b(state, stream_id)
        end

      _ ->
        state
    end
  end

  defp emit_phase_b_over_cap_dispatched(state, stream_id, outcome) do
    :telemetry.execute(
      [:reactive_proxy, :streaming, :phase_b, :over_cap_dispatched],
      %{system_time: System.system_time()},
      %{
        tenant_id: state.tenant_id,
        inbound_stream_id: stream_id,
        outcome: outcome
      }
    )
  end

  # Fire the `:skipped` telemetry now (the mock branch handles the
  # entire request inline; there's no end_stream finalize to run).
  # `complete/1` is idempotent — even if a later finalize path runs,
  # telemetry won't double-fire.
  defp finalize_phase_b_inspection_for_skip(state, stream_id) do
    case Map.fetch(state.streams, stream_id) do
      {:ok, %StreamRec{request_inspection_buffer: nil}} ->
        state

      {:ok, %StreamRec{request_inspection_buffer: buf}} ->
        _ = ReactiveProxy.Proxy.Streaming.InspectionBuffer.complete(buf)
        update_stream_rec(state, stream_id, &%{&1 | request_inspection_buffer: nil})

      :error ->
        state
    end
  end

  # `complete/1` returns `{:ok, decoded}` on success or `{:skip, reason}`
  # in any non-complete terminal state. On `:skip`, body matchers are run
  # against an empty body — same effect as if the body were absent — but
  # URL/header matchers can still match. Either way, the buffer is
  # finalized exactly once and the `:buffered`/`:skipped` telemetry fires.
  defp complete_phase_b_inspection(state, stream_id, rec) do
    case rec.request_inspection_buffer do
      nil ->
        {<<>>, state}

      buf ->
        body =
          case ReactiveProxy.Proxy.Streaming.InspectionBuffer.complete(buf) do
            {:ok, decoded} -> decoded
            {:skip, _reason} -> <<>>
          end

        new_state = update_stream_rec(state, stream_id, &%{&1 | request_inspection_buffer: nil})
        {body, new_state}
    end
  end

  # No mock matched — forward the deferred HEADERS to upstream, then
  # forward the buffered DATA (with end_stream on the last frame), then
  # clear Phase B state so subsequent DATA frames (if any — there shouldn't
  # be any after end_stream) are forwarded directly.
  defp flush_phase_b(state, stream_id) do
    case Map.fetch(state.streams, stream_id) do
      {:ok, %StreamRec{phase_b_eligible?: true} = rec} ->
        {:ok, upstream_id} = H2StreamMap.to_upstream(state.stream_map, stream_id)

        headers = rec.phase_b_request_headers || rec.request_headers
        buffered = IO.iodata_to_binary(rec.phase_b_buffered_data)
        has_body? = byte_size(buffered) > 0

        state = forward_headers_to_upstream(state, upstream_id, not has_body?, headers)

        state =
          if has_body? do
            forward_data(
              state,
              :upstream,
              upstream_id,
              true,
              buffered,
              state.upstream_peer_max_frame_size
            )

            state
          else
            state
          end

        update_stream_rec(state, stream_id, fn r ->
          %{
            r
            | phase_b_eligible?: false,
              phase_b_request_headers: nil,
              phase_b_buffered_data: []
          }
        end)

      _ ->
        state
    end
  end

  defp run_test_executor(%State{tenant_id: nil}, _headers, _body), do: :no_mock

  defp run_test_executor(state, headers, body) do
    rule_request =
      state
      |> build_rule_request(headers)
      |> Map.put(:body, body)

    try do
      case ReactiveProxy.Testing.TestExecutor.execute(rule_request, state.tenant_id) do
        {:ok, mock_response} -> {:mock, mock_response}
        _ -> :no_mock
      end
    rescue
      e ->
        Logger.warning(
          "[ByteFaithfulH2Forward] TestExecutor error: " <>
            Exception.format(:error, e, __STACKTRACE__)
        )

        :no_mock
    end
  end

  # `TestExecutor.create_response/1` returns a `%Response{}` shape; the
  # H2 mock serializer (`serve_mock_h2/3`) expects the rule-mock payload
  # shape (`%{status:, headers:, body:}`). Bridge them.
  defp response_to_mock_payload(%ReactiveProxy.Proxy.Response{
         status: status,
         headers: headers,
         body: body
       }) do
    %{status: status, headers: headers, body: body || <<>>}
  end

  defp response_to_mock_payload(other), do: other

  # Emit a HEADERS frame followed by zero or more CONTINUATION frames,
  # respecting the peer's SETTINGS_MAX_FRAME_SIZE (T041 / FR-H-006).
  defp emit_header_frames(state, side, stream_id, end_stream, block, max_frame_size) do
    block_size = byte_size(block)

    if block_size <= max_frame_size do
      flags = compose_headers_flags(end_stream, true)
      write(state, side, build_frame(0x1, flags, stream_id, block))
    else
      <<first::binary-size(max_frame_size), rest::binary>> = block

      write(
        state,
        side,
        build_frame(0x1, compose_headers_flags(end_stream, false), stream_id, first)
      )

      emit_continuation_frames(state, side, stream_id, rest, max_frame_size)
    end
  end

  defp emit_continuation_frames(state, side, stream_id, block, max_frame_size) do
    if byte_size(block) <= max_frame_size do
      write(state, side, build_frame(0x9, 0x4, stream_id, block))
    else
      <<chunk::binary-size(max_frame_size), rest::binary>> = block
      write(state, side, build_frame(0x9, 0x0, stream_id, chunk))
      emit_continuation_frames(state, side, stream_id, rest, max_frame_size)
    end
  end

  # Emit DATA frames respecting peer's SETTINGS_MAX_FRAME_SIZE. END_STREAM
  # is set on the LAST frame.
  defp emit_data_frames(state, side, stream_id, body, max_frame_size) do
    if byte_size(body) <= max_frame_size do
      write(state, side, build_frame(0x0, 0x1, stream_id, body))
    else
      <<chunk::binary-size(max_frame_size), rest::binary>> = body
      write(state, side, build_frame(0x0, 0x0, stream_id, chunk))
      emit_data_frames(state, side, stream_id, rest, max_frame_size)
    end
  end

  # Forward a DATA payload, fragmenting if it exceeds peer max_frame_size.
  # END_STREAM, if set, applies only to the last fragment.
  defp forward_data(state, side, stream_id, end_stream, payload, max_frame_size) do
    if byte_size(payload) <= max_frame_size do
      flags = if end_stream, do: 0x1, else: 0x0
      write(state, side, build_frame(0x0, flags, stream_id, payload))
    else
      <<chunk::binary-size(max_frame_size), rest::binary>> = payload
      write(state, side, build_frame(0x0, 0x0, stream_id, chunk))
      forward_data(state, side, stream_id, end_stream, rest, max_frame_size)
    end
  end

  # Eagerly refill the proxy's recv window for `bytes` just consumed on
  # `side` (`:inbound` or `:upstream`). Sends WINDOW_UPDATE for both the
  # connection (stream_id 0) and the specific stream so the peer's send
  # window reopens immediately. Required because the peer's recv-window
  # (e.g. browser's) is too far away to drive the proxy's recv-window with
  # upstream — the proxy must signal its own consumption.
  defp replenish_recv_window(_state, _side, _stream_id, 0), do: :ok

  defp replenish_recv_window(state, side, stream_id, bytes) when bytes > 0 do
    increment = bytes
    write(state, side, build_frame(0x8, 0x0, 0, <<0::1, increment::31>>))
    write(state, side, build_frame(0x8, 0x0, stream_id, <<0::1, increment::31>>))
    :ok
  end

  ## ── BodyTee init helpers ──────────────────────────────────────────────

  # Initialize the request body tee for `stream_id`. Computes URL,
  # content-type, and overflow strategy (spill_to_file vs truncate) from
  # the request headers + tenant settings, allocates a record_id (used as
  # the file basename if we spill), and stashes URL + record_id on the
  # StreamRec so do_emit_recording reuses them.
  #
  # T044: also allocates a per-stream `InspectionBuffer` when the streaming
  # decision says `inspection_buffer: :allocate` AND the request actually
  # has a body (`end_stream: false` on HEADERS). The buffer is fed alongside
  # the BodyTee from inbound DATA frames in `accumulate_request_data/3` and
  # finalized when the inbound DATA arrives with `end_stream: true`.
  defp init_request_body_tee(state, stream_id, end_stream, headers) do
    {pseudo, regular} =
      Enum.split_with(headers, fn {k, _} -> String.starts_with?(k, ":") end)

    scheme = pseudo_value(pseudo, ":scheme") || "http"
    authority = pseudo_value(pseudo, ":authority") || ""
    path = pseudo_value(pseudo, ":path") || "/"
    {clean_path, _query} = split_path_and_query(path)
    url = build_url(scheme, authority, clean_path)
    content_type = header_value(regular, "content-type") || "application/octet-stream"
    record_id = Uniq.UUID.uuid7()

    on_overflow =
      if state.tenant_id,
        do: BodyStorage.overflow_strategy_for(url, state.tenant_id),
        else: :truncate

    tee =
      BodyTee.init(
        on_overflow: on_overflow,
        threshold: BodyStorage.inline_threshold(),
        tenant_id: state.tenant_id,
        record_id: record_id,
        url: url,
        content_type: content_type
      )

    inspection_buffer = maybe_allocate_request_inspection_buffer(state, end_stream, regular)

    update_stream_rec(state, stream_id, fn rec ->
      %{
        rec
        | request_body_tee: tee,
          record_id: record_id,
          request_url: url,
          request_inspection_buffer: inspection_buffer
      }
    end)
  end

  defp maybe_allocate_request_inspection_buffer(_state, true, _regular), do: nil

  defp maybe_allocate_request_inspection_buffer(state, false, regular) do
    decision =
      case state.streaming_decision do
        %{} = d -> d
        _ -> %{inspection_buffer: :skip}
      end

    encoding = parse_content_encoding(header_value(regular, "content-encoding"))

    ReactiveProxy.Proxy.Streaming.Forwarder.maybe_allocate_buffer(
      decision,
      encoding,
      tenant_id: state.tenant_id
    )
  end

  defp parse_content_encoding(nil), do: :identity
  defp parse_content_encoding(""), do: :identity

  defp parse_content_encoding(value) when is_binary(value) do
    case value |> String.trim() |> String.downcase() do
      "" -> :identity
      "identity" -> :identity
      "gzip" -> :gzip
      "x-gzip" -> :gzip
      "deflate" -> :deflate
      "br" -> :br
      "zstd" -> :zstd
      _ -> :unsupported
    end
  end

  # Initialize the response body tee for `inbound_id`. Reuses the URL +
  # record_id that init_request_body_tee already stashed on the StreamRec;
  # picks content-type from response headers so the on-disk extension
  # matches the response body type.
  defp init_response_body_tee(state, inbound_id, headers) do
    case Map.fetch(state.streams, inbound_id) do
      {:ok, rec} ->
        regular = Enum.reject(headers, fn {k, _} -> String.starts_with?(k, ":") end)
        url = rec.request_url || ""
        content_type = header_value(regular, "content-type") || "application/octet-stream"

        on_overflow =
          if state.tenant_id && url != "",
            do: BodyStorage.overflow_strategy_for(url, state.tenant_id),
            else: :truncate

        tee =
          BodyTee.init(
            on_overflow: on_overflow,
            threshold: BodyStorage.inline_threshold(),
            tenant_id: state.tenant_id,
            record_id: rec.record_id || Uniq.UUID.uuid7(),
            url: url,
            content_type: content_type
          )

        %{state | streams: Map.put(state.streams, inbound_id, %{rec | response_body_tee: tee})}

      :error ->
        state
    end
  end

  defp header_value(headers, key) do
    Enum.find_value(headers, fn {k, v} -> if String.downcase(k) == key, do: v end)
  end

  # Walk all live streams and discard any open file-mode tee. Called from
  # connection teardown so a crashed forwarder doesn't leak partial files.
  # finalize_completed_streams (via mark_completed) is the happy path; this
  # is the safety net.
  defp discard_open_body_tees(%State{streams: streams}) do
    Enum.each(streams, fn {_id, rec} ->
      if rec.request_body_tee, do: BodyTee.discard(rec.request_body_tee)
      if rec.response_body_tee, do: BodyTee.discard(rec.response_body_tee)
      # T044: release any unfinalized inspection buffer so the
      # `:body_inspection, :skipped` telemetry fires once. Streams that
      # reached end_stream have already completed and cleared the field.
      if rec.request_inspection_buffer,
        do: ReactiveProxy.Proxy.Streaming.InspectionBuffer.release(rec.request_inspection_buffer)
    end)

    :ok
  end

  ## ── public introspection (FR-016a) ────────────────────────────────────

  @doc """
  Returns `true` if the H2Codec currently holds a `StreamBudget` claim for
  `inbound_stream_id`. Returns `false` if the stream was never opened or if
  the claim has already been released (normal end-stream, RST from either
  side, legacy fallback, mock completion, or connection-teardown sweep).

  Read-only — does not mutate state. Useful for tests and observability
  consumers verifying admission accounting.
  """
  @spec stream_claimed?(State.t(), pos_integer()) :: boolean()
  def stream_claimed?(%State{streams: streams}, inbound_stream_id) do
    case Map.get(streams, inbound_stream_id) do
      %StreamRec{claimed?: claimed?} -> claimed?
      _ -> false
    end
  end

  ## ── helpers ───────────────────────────────────────────────────────────

  # Returns `{:ok, state, upstream_id}` on a fresh allocation or an existing
  # mapping; `{:refused, state}` when StreamBudget rejects the claim and the
  # caller must emit RST_STREAM(REFUSED_STREAM) and abort processing for this
  # stream id.
  defp ensure_stream(state, inbound_stream_id) do
    case H2StreamMap.to_upstream(state.stream_map, inbound_stream_id) do
      {:ok, upstream_id} ->
        {:ok, state, upstream_id}

      :error ->
        case ReactiveProxy.Proxy.StreamBudget.claim_stream(state.tenant_id) do
          :ok ->
            {:ok, upstream_id, sm} = H2StreamMap.allocate(state.stream_map, inbound_stream_id)
            sm = H2StreamMap.mark_state(sm, inbound_stream_id, :open)
            new_state = %{state | stream_map: sm, streams_total: state.streams_total + 1}

            new_state =
              update_stream_rec(new_state, inbound_stream_id, fn rec ->
                %{rec | claimed?: true}
              end)

            emit_stream_start(new_state, inbound_stream_id, upstream_id)
            {:ok, new_state, upstream_id}

          {:error, :budget_exhausted} ->
            :telemetry.execute(
              [:reactive_proxy, :streaming, :h2, :stream, :refused],
              %{count: 1},
              %{
                tenant_id: state.tenant_id,
                inbound_stream_id: inbound_stream_id,
                reason: :budget_exhausted
              }
            )

            {:refused, state}
        end
    end
  end

  defp mark_completed(state, inbound_id) do
    sm = H2StreamMap.mark_state(state.stream_map, inbound_id, :closed)
    state = %{state | stream_map: sm}
    emit_recording(state, inbound_id)
    emit_stream_stop(state, inbound_id)
    state = release_stream_budget(state, inbound_id)
    # T044: release any inspection buffer that didn't reach end_stream
    # (e.g. upstream replied + RST'd before client finished sending body).
    # Fires `:body_inspection, :skipped` if it was still buffering.
    case Map.fetch(state.streams, inbound_id) do
      {:ok, %StreamRec{request_inspection_buffer: buf}} when not is_nil(buf) ->
        _ = ReactiveProxy.Proxy.Streaming.InspectionBuffer.release(buf)

      _ ->
        :ok
    end

    # Drop the stream entry to bound memory; pruning the map is the same idea.
    new_streams = Map.delete(state.streams, inbound_id)
    %{state | streams: new_streams, stream_map: H2StreamMap.prune_closed(state.stream_map)}
  end

  # FR-016a: release a previously claimed StreamBudget slot exactly once.
  # Idempotent — flips claimed? to false so a second call is a no-op.
  defp release_stream_budget(%State{} = state, inbound_id) do
    case Map.fetch(state.streams, inbound_id) do
      {:ok, %StreamRec{claimed?: true} = rec} ->
        :ok = ReactiveProxy.Proxy.StreamBudget.release_stream(state.tenant_id)
        %{state | streams: Map.put(state.streams, inbound_id, %{rec | claimed?: false})}

      _ ->
        state
    end
  end

  # FR-016a: connection-teardown sweep. Releases any streams still claimed
  # at termination (idle timeout, :tcp_closed, :ssl_closed, crash) so the
  # per-tenant budget doesn't leak.
  defp sweep_claimed_streams(%State{streams: streams, tenant_id: tenant_id}) do
    Enum.each(streams, fn
      {_id, %StreamRec{claimed?: true}} ->
        :ok = ReactiveProxy.Proxy.StreamBudget.release_stream(tenant_id)

      _ ->
        :ok
    end)

    :ok
  end

  ## ── mock/rule fallback (T040, FR-H-013/013a) ──────────────────────────

  # Run the rule engine on the parsed view of an incoming HEADERS frame.
  # Returns `:unchanged`, `{:mock, mock}`, or `{:transformed, request}`.
  # Errors (no engine available, malformed rule, etc.) are logged and treated
  # as `:unchanged` — the byte-faithful path stays open.
  defp check_rules_for_stream(%State{tenant_id: nil}, _headers), do: :unchanged

  defp check_rules_for_stream(state, headers) do
    cond do
      demo_mock_trigger?(headers) ->
        {:mock,
         %{
           status: 418,
           headers: %{"content-type" => "application/json", "x-byte-faithful-mock" => "true"},
           body:
             ~s|{"mocked":true,"by":"byte_faithful_h2_forward","reason":"x-bf-mock-demo header"}\n|
         }}

      true ->
        run_rule_engine(state, headers)
    end
  end

  # Demo trigger for T040: requests carrying `x-bf-mock-demo: 1` trigger a
  # synthetic mock and exercise the GOAWAY-and-reconnect fallback path. This
  # is gated behind `config :reactive_proxy, :byte_faithful_h2_demo_trigger`
  # (defaults to false) so production deployments aren't exposed via a
  # client-controlled header. Tests/dev set the flag to true explicitly.
  defp demo_mock_trigger?(headers) do
    Application.get_env(:reactive_proxy, :byte_faithful_h2_demo_trigger, false) and
      Enum.any?(headers, fn
        {"x-bf-mock-demo", "1"} -> true
        _ -> false
      end)
  end

  defp run_rule_engine(state, headers) do
    try do
      rule_request = build_rule_request(state, headers)

      case ReactiveProxy.Proxy.RoutingRuleEngine.apply_with_decision(
             rule_request,
             state.tenant_id
           ) do
        {:unchanged, _} -> :unchanged
        {:mock, mock} -> {:mock, mock}
        {:transformed, req} -> {:transformed, req}
        other -> other
      end
    rescue
      e ->
        Logger.warning(
          "[ByteFaithfulH2Forward] rule engine error: #{Exception.format(:error, e, __STACKTRACE__)}"
        )

        :unchanged
    end
  end

  defp build_rule_request(state, headers) do
    {pseudo, regular} = Enum.split_with(headers, fn {k, _} -> String.starts_with?(k, ":") end)
    method = pseudo_value(pseudo, ":method") || "GET"
    scheme = pseudo_value(pseudo, ":scheme") || "http"
    authority = pseudo_value(pseudo, ":authority") || ""
    path = pseudo_value(pseudo, ":path") || "/"
    {clean_path, query_params} = split_path_and_query(path)
    headers_map = headers_to_map(regular)

    {host, port} =
      case String.split(authority, ":", parts: 2) do
        [h] -> {h, default_port_for_scheme(scheme)}
        [h, p] -> {h, parse_port_or_default(p, default_port_for_scheme(scheme))}
      end

    %{
      method: method,
      url: "#{scheme}://#{authority}#{path}",
      headers: headers_map,
      host: host,
      path: clean_path,
      query_string: query_string_of(path),
      query_params: query_params,
      scheme: scheme,
      port: port,
      client_ip: state.client_ip || "127.0.0.1",
      tenant_id: state.tenant_id,
      body: <<>>
    }
  end

  defp default_port_for_scheme("https"), do: 443
  defp default_port_for_scheme(_), do: 80

  defp parse_port_or_default(p, default) do
    case Integer.parse(p) do
      {n, _} -> n
      :error -> default
    end
  end

  defp query_string_of(path) do
    case String.split(path, "?", parts: 2) do
      [_] -> ""
      [_, q] -> q
    end
  end

  # Trigger fallback for a `:mock` decision: send GOAWAY (allowing in-flight
  # streams ≤ last_stream_id to finish), serve the mock response on the
  # triggering stream over the inbound socket, refuse subsequent new streams
  # with REFUSED_STREAM (handled in the `:draining` HEADERS clause).
  defp trigger_fallback_with_mock(state, inbound_id, mock) do
    # Order matters per RFC 7540 §6.8: deliver the response to the trigger
    # stream BEFORE sending GOAWAY. last_stream_id in the GOAWAY then
    # includes this stream (it WAS processed). Otherwise curl/clients see
    # GOAWAY with last_stream_id < trigger_stream_id and abandon the stream.
    emit_fallback_triggered(state, inbound_id, :mock)
    state = serve_mock_h2(state, inbound_id, mock)
    state = send_goaway(state, inbound_id, :mock)
    mark_completed_as(state, inbound_id, :mock)
  end

  defp trigger_fallback_with_rst(state, inbound_id, trigger_reason) do
    emit_fallback_triggered(state, inbound_id, trigger_reason)
    write(state, :inbound, build_frame(0x3, 0x0, inbound_id, <<refused_stream_code()::32>>))
    state = send_goaway(state, inbound_id, trigger_reason)
    mark_completed_as(state, inbound_id, :parse_reserialize)
  end

  defp send_goaway(state, trigger_stream_id, trigger) do
    # last_stream_id is the highest stream we WILL process. We just processed
    # the trigger stream (via mock response or RST_STREAM), so include it.
    last_id = max(H2StreamMap.last_completed_inbound_id(state.stream_map), trigger_stream_id)

    Logger.debug(fn ->
      "[ByteFaithfulH2Forward] fallback (#{inspect(trigger)}) sending GOAWAY " <>
        "last_stream_id=#{last_id}"
    end)

    write(
      state,
      :inbound,
      build_goaway_frame(last_id, _no_error = 0x0, "byte-faithful fallback")
    )

    %{state | mode: :draining}
  end

  defp build_goaway_frame(last_stream_id, error_code, debug) do
    payload =
      <<0::1, last_stream_id::31, error_code::32>> <> debug

    <<byte_size(payload)::24, 0x7::8, 0x0::8, 0::1, 0::31, payload::binary>>
  end

  # Encode the mock response as H2 HEADERS + DATA frames on the inbound side.
  # Pseudo-header `:status` first (per RFC 7540 §8.1.2.4), then headers,
  # then body as one or more DATA frames; last DATA carries END_STREAM.
  defp serve_mock_h2(state, inbound_id, mock) do
    {status, mock_headers, body} = extract_mock_parts(mock)
    body_bin = body || <<>>

    h2_headers = [
      {":status", Integer.to_string(status)}
      | normalize_mock_headers(mock_headers)
    ]

    {:ok, reblock, encoder_after} = H2HpackCodecPair.encode(state.inbound_codec, h2_headers)
    state = %{state | inbound_codec: encoder_after}
    end_stream_on_headers? = body_bin == <<>>

    emit_header_frames(
      state,
      :inbound,
      inbound_id,
      end_stream_on_headers?,
      reblock,
      state.inbound_peer_max_frame_size
    )

    unless end_stream_on_headers? do
      emit_data_frames(state, :inbound, inbound_id, body_bin, state.inbound_peer_max_frame_size)
    end

    # Track for recording (response_status + body). The response tee was
    # never initialized via finalize_upstream_headers (we never got an
    # upstream response — we faked one), so init it here against the mock
    # headers and capture the synthetic body into it.
    state = init_response_body_tee(state, inbound_id, h2_headers)

    update_stream_rec(state, inbound_id, fn rec ->
      tee = rec.response_body_tee || BodyTee.init(on_overflow: :discard)

      %{
        rec
        | response_status: status,
          response_headers: rec.response_headers ++ h2_headers,
          response_body_tee: BodyTee.capture(tee, body_bin)
      }
    end)
  end

  defp extract_mock_parts(%{status: status} = mock) do
    {status, Map.get(mock, :headers, %{}), Map.get(mock, :body)}
  end

  defp extract_mock_parts(_), do: {200, %{}, <<>>}

  defp normalize_mock_headers(headers) when is_map(headers) do
    Enum.flat_map(headers, fn
      {k, vs} when is_list(vs) -> Enum.map(vs, fn v -> {to_string(k), to_string(v)} end)
      {k, v} -> [{to_string(k), to_string(v)}]
    end)
  end

  defp normalize_mock_headers(headers) when is_list(headers) do
    Enum.map(headers, fn {k, v} -> {to_string(k), to_string(v)} end)
  end

  defp normalize_mock_headers(_), do: []

  defp mark_completed_as(state, inbound_id, forwarding_mode) do
    state = override_forwarding_mode(state, inbound_id, forwarding_mode)
    mark_completed(state, inbound_id)
  end

  # Override forwarding_mode for fallback streams so emit_recording records
  # them as :mock or :parse_reserialize instead of the default :byte_faithful.
  defp override_forwarding_mode(state, inbound_id, mode) do
    update_stream_rec(state, inbound_id, fn rec -> %{rec | forwarding_mode_override: mode} end)
  end

  defp ensure_stream_rec(%State{} = state, stream_id) do
    case Map.fetch(state.streams, stream_id) do
      {:ok, _} ->
        state

      :error ->
        rec = %StreamRec{
          started_at: DateTime.utc_now(),
          started_mono: System.monotonic_time(:microsecond)
        }

        %{state | streams: Map.put(state.streams, stream_id, rec)}
    end
  end

  defp update_stream_rec(%State{} = state, stream_id, fun) do
    %State{} = state = ensure_stream_rec(state, stream_id)
    rec = Map.fetch!(state.streams, stream_id)
    %{state | streams: Map.put(state.streams, stream_id, fun.(rec))}
  end

  defp accumulate_request_data(state, stream_id, payload) do
    update_stream_rec(state, stream_id, fn rec ->
      tee = rec.request_body_tee || BodyTee.init(on_overflow: :discard)

      # T044: feed the **decoded** DATA payload (H2 DATA frames carry no
      # transport-level framing — `payload` is already body-bytes) into the
      # InspectionBuffer alongside the byte-faithful tee.
      ib_after = feed_request_inspection_buffer(rec.request_inspection_buffer, payload)

      %{
        rec
        | request_body_tee: BodyTee.capture(tee, payload),
          request_inspection_buffer: ib_after
      }
    end)
  end

  defp feed_request_inspection_buffer(nil, _payload), do: nil
  defp feed_request_inspection_buffer(buf, <<>>), do: buf

  defp feed_request_inspection_buffer(buf, payload) when is_binary(payload) do
    case ReactiveProxy.Proxy.Streaming.InspectionBuffer.feed(buf, payload) do
      {:ok, next} -> next
      {:over_cap, next} -> next
      {:over_time, next} -> next
      {:encoding_unsupported, next} -> next
    end
  end

  # Called once when the inbound DATA frame's `end_stream` is set. Fires
  # `:buffered` (or `:skipped`) telemetry exactly once per stream. The
  # decoded view is dropped — matcher re-evaluation against the buffered
  # body is Phase B (T044 follow-up).
  defp finalize_request_inspection_buffer(state, stream_id) do
    case Map.fetch(state.streams, stream_id) do
      {:ok, %StreamRec{request_inspection_buffer: nil}} ->
        state

      {:ok, %StreamRec{request_inspection_buffer: buf} = rec} ->
        _ = ReactiveProxy.Proxy.Streaming.InspectionBuffer.complete(buf)
        new_rec = %{rec | request_inspection_buffer: nil}
        %{state | streams: Map.put(state.streams, stream_id, new_rec)}

      :error ->
        state
    end
  end

  defp accumulate_response_data(state, stream_id, payload) do
    update_stream_rec(state, stream_id, fn rec ->
      tee = rec.response_body_tee || BodyTee.init(on_overflow: :discard)
      %{rec | response_body_tee: BodyTee.capture(tee, payload)}
    end)
  end

  defp extract_status(headers) do
    case Enum.find(headers, fn {k, _} -> k == ":status" end) do
      {_, v} ->
        case Integer.parse(v) do
          {n, _} -> n
          :error -> nil
        end

      _ ->
        nil
    end
  end

  ## ── recording ─────────────────────────────────────────────────────────

  # Wrapped in try/rescue so recorder errors never affect forwarding.
  defp emit_recording(%State{tenant_id: nil}, _inbound_id), do: :ok

  defp emit_recording(state, inbound_id) do
    case Map.fetch(state.streams, inbound_id) do
      :error ->
        :ok

      {:ok, rec} ->
        try do
          do_emit_recording(state, inbound_id, rec)
        rescue
          e ->
            Logger.error(
              "[ByteFaithfulH2Forward] failed to record exchange: #{inspect(e)}\n" <>
                Exception.format_stacktrace(__STACKTRACE__)
            )
        end
    end
  end

  defp do_emit_recording(state, inbound_id, rec) do
    {pseudo, regular} =
      Enum.split_with(rec.request_headers, fn {k, _} -> String.starts_with?(k, ":") end)

    method = pseudo_value(pseudo, ":method") || "GET"
    scheme = pseudo_value(pseudo, ":scheme") || "http"
    authority = pseudo_value(pseudo, ":authority") || ""
    path = pseudo_value(pseudo, ":path") || "/"
    {clean_path, query_params} = split_path_and_query(path)

    request_headers_map = headers_to_map(regular)

    {_resp_pseudo, resp_regular} =
      Enum.split_with(rec.response_headers, fn {k, _} -> String.starts_with?(k, ":") end)

    response_headers_map = headers_to_map(resp_regular)
    response_status = rec.response_status || 0

    response_time_us = System.monotonic_time(:microsecond) - rec.started_mono

    # Finalize both BodyTees. Each returns either an inline binary, a
    # file-spilled path, or a discarded marker. The recording shape differs:
    # inline goes via `body` + `original_body_size` (recorder runs redaction
    # + BodyStorage.store_body); file-spilled goes via `body_storage`
    # short-circuit so the file is registered as-is.
    {request_body, request_original_size, request_body_storage, request_content_type_for_storage} =
      BodyTee.to_recording_result(rec.request_body_tee, request_headers_map)

    {response_body, _response_original_size, response_body_storage,
     response_content_type_for_storage} =
      BodyTee.to_recording_result(rec.response_body_tee, response_headers_map)

    prepared_request =
      %{
        record_id: rec.record_id || Uniq.UUID.uuid7(),
        method: method,
        url: rec.request_url || build_url(scheme, authority, clean_path),
        headers: request_headers_map,
        query_params: query_params,
        body: request_body,
        client_ip: state.client_ip || "127.0.0.1",
        user_agent: Map.get(request_headers_map, "user-agent"),
        requested_at: rec.started_at,
        user_id: nil,
        proxy_user_id: nil,
        tenant_id: state.tenant_id,
        auth_method: nil,
        auth_ip: state.client_ip || "127.0.0.1",
        client_protocol: "HTTP/2",
        forwarding_mode: rec.forwarding_mode_override || state.forwarding_mode_default,
        record_execution: false,
        original_body_size: request_original_size,
        inbound_connection_id: state.inbound_connection_id,
        request_trailing_headers: []
      }
      |> maybe_put(:body_storage, request_body_storage)
      |> maybe_put(:content_type, request_content_type_for_storage)

    response_struct =
      %ReactiveProxy.Proxy.Response{
        status: response_status,
        headers: response_headers_map,
        body: response_body,
        trailers: [],
        private: %{
          protocol_version: "HTTP/2",
          protocol_negotiated: true,
          alpn_protocol: alpn_for_entry(state.entry_point),
          http2_stream_id: inbound_id,
          http2_multiplexed: state.streams_total > 1
        }
      }
      |> maybe_put_response_storage(response_body_storage)
      |> maybe_put_response_content_type(response_content_type_for_storage)

    ReactiveProxy.Proxy.HttpExchangeRecorder.record_exchange_async(
      prepared_request,
      response_struct,
      response_time_us
    )

    _ = inbound_id
    :ok
  end

  defp maybe_put(map, _key, nil), do: map
  defp maybe_put(map, key, value), do: Map.put(map, key, value)

  defp maybe_put_response_storage(response, nil), do: response

  defp maybe_put_response_storage(response, {:ok, _} = storage) do
    Map.put(response, :body_storage, storage)
  end

  defp maybe_put_response_content_type(response, nil), do: response

  defp maybe_put_response_content_type(response, content_type) do
    # Stash content-type in private so downstream code can pick it up if
    # needed; harmless when ignored.
    private = Map.get(response, :private, %{})
    %{response | private: Map.put(private, :content_type, content_type)}
  end

  defp pseudo_value(headers, key) do
    case List.keyfind(headers, key, 0) do
      {_, v} -> v
      _ -> nil
    end
  end

  # RFC 6265 §3: Set-Cookie MUST NOT be combined with comma folding, since
  # cookie values legally contain commas (e.g. expires dates). For other
  # headers, RFC 7230 §3.2.2 allows comma-folding of duplicate field names.
  defp headers_to_map(headers) do
    Enum.reduce(headers, %{}, fn {k, v}, acc ->
      key = String.downcase(k)

      cond do
        key == "set-cookie" ->
          Map.update(acc, key, [v], fn
            existing when is_list(existing) -> existing ++ [v]
            existing -> [existing, v]
          end)

        true ->
          Map.update(acc, key, v, fn existing -> existing <> ", " <> v end)
      end
    end)
  end

  defp build_url(scheme, authority, path) do
    "#{scheme}://#{authority}#{path}"
  end

  defp split_path_and_query(path) do
    case String.split(path, "?", parts: 2) do
      [p] -> {p, %{}}
      [p, q] -> {p, parse_query_string(q)}
    end
  end

  defp parse_query_string(""), do: %{}

  defp parse_query_string(q) do
    q
    |> URI.decode_query()
  rescue
    _ -> %{}
  end

  defp alpn_for_entry(:h2_alpn), do: "h2"
  defp alpn_for_entry(_), do: nil

  defp compose_headers_flags(end_stream, end_headers) do
    Bitwise.bor(if(end_stream, do: 0x1, else: 0), if(end_headers, do: 0x4, else: 0))
  end

  defp build_frame(type, flags, stream_id, payload) do
    <<byte_size(payload)::24, type::8, flags::8, 0::1, stream_id::31, payload::binary>>
  end

  defp send_initial_server_settings(state) do
    # Empty SETTINGS frame; the client will ACK it.
    write(state, :inbound, build_frame(0x4, 0x0, 0, <<>>))
    :ok
  end

  defp write(state, :inbound, frame),
    do: do_write(state.inbound_sock, state.inbound_transport, frame)

  defp write(state, :upstream, frame),
    do: do_write(state.upstream_sock, state.upstream_transport, frame)

  defp do_write(_sock, nil, _frame), do: :ok
  defp do_write(sock, :gen_tcp, frame), do: :gen_tcp.send(sock, frame)
  defp do_write(sock, :ssl, frame), do: :ssl.send(sock, frame)

  defp socket_transport(sock) when is_port(sock), do: :gen_tcp
  defp socket_transport(sock) when is_tuple(sock) and elem(sock, 0) == :sslsocket, do: :ssl
  defp socket_transport(_), do: :gen_tcp

  # `active: :once` gives us per-message backpressure: the kernel delivers
  # exactly one TCP/SSL message, then waits for us to re-arm via re_arm/2.
  # This prevents unbounded mailbox growth on fast peers + slow proxy.
  defp activate(sock, :gen_tcp) do
    case :inet.setopts(sock, active: :once) do
      :ok -> :ok
      {:error, _} -> :inet.setopts(sock, active: :once, packet: :raw, mode: :binary)
    end
  end

  defp activate(sock, :ssl) do
    case :ssl.setopts(sock, active: :once) do
      :ok -> :ok
      {:error, _} -> :ssl.setopts(sock, active: :once, packet: :raw, mode: :binary)
    end
  end

  defp re_arm(sock, :gen_tcp), do: :inet.setopts(sock, active: :once) |> ensure_ok()
  defp re_arm(sock, :ssl), do: :ssl.setopts(sock, active: :once) |> ensure_ok()

  defp ensure_ok(:ok), do: :ok
  # If the socket was closed between message delivery and re-arm, setopts
  # returns `{:error, :einval}` (closed) or `{:error, :closed}`. The loop
  # will receive `{:tcp_closed, _}` / `{:ssl_closed, _}` shortly; ignore.
  defp ensure_ok({:error, _}), do: :ok

  defp refused_stream_code, do: 0x7

  defp summary(state) do
    %{
      streams_total: state.streams_total,
      bytes_in: state.bytes_in,
      bytes_out: state.bytes_out,
      close_reason: state.close_reason,
      mode: state.mode,
      duration_us: System.monotonic_time(:microsecond) - state.start_mono
    }
  end

  ## ── telemetry ─────────────────────────────────────────────────────────

  defp emit_start(state) do
    :telemetry.execute(
      [:reactive_proxy, :byte_faithful, :h2, :connection, :start],
      %{system_time: System.system_time()},
      %{
        tenant_id: state.tenant_id,
        entry_point: state.entry_point,
        inbound_connection_id: state.inbound_connection_id
      }
    )
  end

  defp emit_stop(state) do
    :telemetry.execute(
      [:reactive_proxy, :byte_faithful, :h2, :connection, :stop],
      %{
        duration_us: System.monotonic_time(:microsecond) - state.start_mono,
        streams_total: state.streams_total,
        bytes_in: state.bytes_in,
        bytes_out: state.bytes_out
      },
      %{
        tenant_id: state.tenant_id,
        entry_point: state.entry_point,
        close_reason: state.close_reason,
        inbound_connection_id: state.inbound_connection_id
      }
    )
  end

  defp emit_stream_start(state, inbound_id, upstream_id) do
    measurements = %{system_time: System.system_time()}

    metadata = %{
      tenant_id: state.tenant_id,
      inbound_stream_id: inbound_id,
      upstream_stream_id: upstream_id,
      inbound_connection_id: state.inbound_connection_id
    }

    # Legacy 022 namespace (kept for the migration window per
    # contracts/telemetry-events.md).
    :telemetry.execute(
      [:reactive_proxy, :byte_faithful, :h2, :stream, :start],
      measurements,
      metadata
    )

    # Feature 023 streaming namespace.
    :telemetry.execute(
      [:reactive_proxy, :streaming, :h2, :stream, :start],
      measurements,
      metadata
    )
  end

  defp emit_stream_stop(state, inbound_id) do
    measurements = %{
      duration_us: System.monotonic_time(:microsecond) - state.start_mono,
      bytes_request: 0,
      bytes_response: 0
    }

    metadata = %{
      tenant_id: state.tenant_id,
      inbound_stream_id: inbound_id,
      forwarding_mode: state.forwarding_mode_default,
      close_reason: :end_stream,
      inbound_connection_id: state.inbound_connection_id
    }

    :telemetry.execute(
      [:reactive_proxy, :byte_faithful, :h2, :stream, :stop],
      measurements,
      metadata
    )

    :telemetry.execute(
      [:reactive_proxy, :streaming, :h2, :stream, :stop],
      measurements,
      metadata
    )
  end

  defp emit_fallback_triggered(state, inbound_id, trigger) do
    :telemetry.execute(
      [:reactive_proxy, :byte_faithful, :h2, :fallback, :triggered],
      %{},
      %{
        tenant_id: state.tenant_id,
        inbound_stream_id: inbound_id,
        trigger: trigger,
        inbound_connection_id: state.inbound_connection_id
      }
    )
  end
end
