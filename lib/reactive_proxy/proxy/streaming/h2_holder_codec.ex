defmodule ReactiveProxy.Proxy.Streaming.H2HolderCodec do
  @moduledoc """
  Lean alternative to `Streaming.H2Codec` that uses
  `H2ConnectionHolder` for upstream connections. One instance per
  inbound H2 connection. Closes the FR-017b gap end-to-end.

  This is the streaming H2 path's intended shape post-T045h: the codec
  owns only the inbound side (inbound socket, inbound HPACK pair,
  inbound flow control, inbound stream map) and uses the holder to
  multiplex outbound streams onto a shared upstream connection.

  **First-pass scope** (intentionally narrow):

    * Plain forwarding only — no mock or rule fallback. Tenants that
      need those routes go to the legacy parse-and-reserialize path
      via `force_parse_reserialize: true`.
    * Single-frame HEADERS only on both sides; CONTINUATION not
      handled.
    * No StreamBudget integration yet (the existing H2Codec covers it
      at the inbound side; we'll wire it back in once this path
      proves out).
    * Idle timeout 30s (matches existing H2Codec).
    * Activated behind a feature flag in `Streaming.Forwarder`; the
      existing `H2Codec` remains the default until canary validation
      finishes.

  See `specs/023-streaming-proxy/contracts/h2-connection-holder.md`.
  """

  require Logger
  import Bitwise, only: [|||: 2]

  alias ReactiveProxy.BodyStorage

  alias ReactiveProxy.Proxy.Streaming.{
    H2ConnectionHolder,
    H2FlowControl,
    H2FrameRouter,
    H2HpackCodecPair,
    Recording
  }

  alias ReactiveProxy.Proxy.StreamBudget

  @h2_refused_stream 0x7

  @rfc_default_window 65_535
  @h2_protocol_error 0x1
  @h2_no_error 0x0
  @h2_internal_error 0x2
  @idle_timeout_ms 30_000

  @doc """
  Run the codec for one inbound H2 connection. Blocks until the
  connection closes (inbound socket close, GOAWAY drain, or
  fatal protocol error).

  Required opts:

    * `:tenant_id` — opaque tenant id (also keys the holder registry)
    * `:client_ip` — used for telemetry
    * `:upstream_scheme` — `:http` | `:https`. Determines whether to
      open plaintext or TLS upstream connections.

  Optional:

    * `:idle_timeout_ms` — defaults to 30_000.
    * `:prefix_bytes` — bytes already consumed from the inbound socket
      before this codec was invoked (e.g. the dispatcher already read
      the H2 preface and possibly some frames after it). Replayed
      through the parser before activating the socket.
  """
  @spec handle_connection(
          inbound_socket :: :gen_tcp.socket() | :ssl.sslsocket(),
          opts :: keyword()
        ) :: {:ok, summary :: map()} | {:error, term()}
  def handle_connection(inbound_socket, opts) do
    state = init_state(inbound_socket, opts)
    prefix_bytes = Keyword.get(opts, :prefix_bytes, <<>>)

    try do
      state = send_initial_server_settings(state)

      # Replay any prefix bytes the caller already consumed (typically
      # the H2 preface + any frames the dispatcher peeked at to decide
      # routing).
      state =
        if byte_size(prefix_bytes) > 0,
          do: feed_inbound(state, prefix_bytes),
          else: state

      :ok =
        case set_active(state.inbound_socket, state.inbound_transport, :once) do
          :ok ->
            :ok

          err ->
            Logger.warning("[H2HolderCodec] inbound activate failed: #{inspect(err)}")
            err
        end

      final = loop(state)
      {:ok, summary(final)}
    catch
      kind, reason ->
        Logger.error(
          "[H2HolderCodec] terminating: " <>
            Exception.format(kind, reason, __STACKTRACE__)
        )

        cleanup_streams(state, {kind, reason})
        {:error, {kind, reason}}
    end
  end

  ## ── state ──────────────────────────────────────────────────────────────

  defp init_state(inbound_socket, opts) do
    %{
      inbound_socket: inbound_socket,
      inbound_transport: socket_transport(inbound_socket),
      tenant_id: Keyword.get(opts, :tenant_id),
      client_ip: Keyword.get(opts, :client_ip),
      upstream_scheme: normalize_scheme(Keyword.get(opts, :upstream_scheme, :https)),
      # `:h2_alpn` (TLS) | `:h2c` (cleartext prior-knowledge) | nil. Used
      # solely to populate the recorded exchange's
      # `private.alpn_protocol`.
      entry_point: Keyword.get(opts, :entry_point),
      # Inbound connection id from the dispatcher (HTTP/1.1 CONNECT
      # tunnel record id, or the inbound TCP-level id for h2c). Threaded
      # into recorded exchanges so the UI can group streams by inbound
      # connection.
      inbound_connection_id: Keyword.get(opts, :inbound_connection_id),
      idle_timeout_ms: Keyword.get(opts, :idle_timeout_ms, @idle_timeout_ms),
      # Override for upstream resolution: when set, all streams on this
      # connection use this value as the effective `:authority` for
      # picking the upstream host:port. Set by Http2Handler when the
      # client's `:authority` pseudo-header points at the proxy itself
      # (Mint h2c forward-proxy pattern); the override is the host
      # request header value. Forwarded `:authority` bytes are unchanged.
      upstream_authority_override: Keyword.get(opts, :upstream_authority_override),
      router: H2FrameRouter.new(),
      hpack: H2HpackCodecPair.new(4096, 4096),
      flow: H2FlowControl.new(@rfc_default_window),
      # %{inbound_stream_id => %{handle: stream_handle, ref: reference,
      #                          claimed?: boolean, rec: Recording.Accumulator.t}}
      streams: %{},
      # %{ref => inbound_stream_id} — reverse lookup for holder events
      stream_by_ref: %{},
      bytes_in: 0,
      bytes_out: 0,
      streams_total: 0,
      close_reason: nil,
      open?: true,
      start_mono: System.monotonic_time(:microsecond)
    }
  end

  # Inbound H2 server initial SETTINGS. Raises the per-stream
  # initial_window_size from the RFC default (65,535) to 4 MiB so
  # clients (Mint, browsers) can send larger request bodies on a
  # single stream without immediately blocking on flow-control.
  # The corresponding connection-level expansion is done via a
  # one-shot WINDOW_UPDATE on stream 0 right after SETTINGS so the
  # connection-send window matches the per-stream lift.
  @initial_window_size 4 * 1024 * 1024
  @initial_window_delta @initial_window_size - 65_535

  defp send_initial_server_settings(state) do
    # SETTINGS frame: one entry, INITIAL_WINDOW_SIZE = 4 MiB.
    settings_payload = <<0x4::16, @initial_window_size::32>>
    settings_frame = encode_frame(0x4, 0, 0, settings_payload)
    # Connection-level WINDOW_UPDATE: lift connection recv window to
    # 4 MiB (delta from RFC default). RFC 7540 §5.2.1 — connection
    # window is independent from per-stream initial_window_size.
    window_update_frame = encode_frame(0x8, 0, 0, <<0::1, @initial_window_delta::31>>)

    state
    |> send_inbound(settings_frame)
    |> send_inbound(window_update_frame)
  end

  ## ── main loop ──────────────────────────────────────────────────────────

  defp loop(%{open?: false} = state), do: state

  defp loop(state) do
    receive do
      {tag, sock, data} when sock == state.inbound_socket and tag in [:tcp, :ssl] ->
        state = feed_inbound(state, data)
        _ = set_active(state.inbound_socket, state.inbound_transport, :once)
        loop(state)

      {tag, sock} when sock == state.inbound_socket and tag in [:tcp_closed, :ssl_closed] ->
        Logger.debug("[H2HolderCodec] inbound closed")
        loop(close(state, :inbound_closed))

      {tag, sock, reason}
      when sock == state.inbound_socket and tag in [:tcp_error, :ssl_error] ->
        Logger.debug("[H2HolderCodec] inbound transport error: #{inspect(reason)}")
        loop(close(state, {:inbound_error, reason}))

      {:h2_stream, ref, event} ->
        loop(handle_holder_stream_event(state, ref, event))

      {:h2_holder, _holder_pid, holder_event} ->
        loop(handle_holder_event(state, holder_event))
    after
      state.idle_timeout_ms ->
        Logger.warning("[H2HolderCodec] idle timeout — no traffic for #{state.idle_timeout_ms}ms")
        close(state, :idle_timeout)
    end
  end

  defp close(state, reason) do
    cleanup_streams(state, reason)
    %{state | open?: false, close_reason: state.close_reason || reason}
  end

  defp cleanup_streams(state, _reason) do
    Enum.each(state.streams, fn {sid, stream} ->
      # Emit a recording for any stream still open at teardown so
      # abnormal terminations (inbound socket closed mid-stream, holder
      # crash, idle timeout, codec catch) still produce an exchange
      # row with whatever bytes were captured. Matches legacy H2Codec
      # behavior (which emits via `mark_completed_as` on fallback /
      # crash paths) — without this hook the holder path silently
      # dropped any in-flight stream's recording on abnormal close.
      emit_recording(state, sid, stream)

      try do
        H2ConnectionHolder.reset_stream(stream.handle, h2_cancel())
      catch
        :exit, _ -> :ok
      end

      # FR-016a: release any outstanding StreamBudget claims so the
      # tenant's budget recovers when the codec terminates abnormally.
      if Map.get(stream, :claimed?, false) do
        :ok = StreamBudget.release_stream(state.tenant_id)
      end
    end)
  end

  ## ── inbound frame handling ─────────────────────────────────────────────

  defp feed_inbound(state, data) do
    state = %{state | bytes_in: state.bytes_in + byte_size(data)}

    case H2FrameRouter.feed(state.router, data) do
      {:ok, frames, router} ->
        state = %{state | router: router}
        Enum.reduce(frames, state, &handle_inbound_frame/2)

      {:error, reason} ->
        Logger.warning("[H2HolderCodec] inbound parse error: #{inspect(reason)}")
        send_inbound_goaway(state, @h2_protocol_error)
        close(state, {:inbound_parse_error, reason})
    end
  end

  defp handle_inbound_frame({:headers, sid, end_stream?, end_headers?, header_block}, state) do
    cond do
      not end_headers? ->
        Logger.warning(
          "[H2HolderCodec] inbound HEADERS without END_HEADERS (CONTINUATION not supported)"
        )

        send_inbound_rst(state, sid, @h2_protocol_error)
        state

      Map.has_key?(state.streams, sid) ->
        # HEADERS on an already-open stream are trailers (request-side trailers).
        case H2HpackCodecPair.decode(state.hpack, header_block) do
          {:ok, decoded, hpack} ->
            state = %{state | hpack: hpack}
            entry = Map.fetch!(state.streams, sid)
            _ = H2ConnectionHolder.send_trailers(entry.handle, decoded)
            new_rec = Recording.append_request_headers(entry.rec, decoded)
            %{state | streams: Map.put(state.streams, sid, %{entry | rec: new_rec})}

          {:error, reason} ->
            Logger.warning("[H2HolderCodec] HPACK decode error: #{inspect(reason)}")
            send_inbound_goaway(state, @h2_protocol_error)
            close(state, {:hpack_error, reason})
        end

      true ->
        case H2HpackCodecPair.decode(state.hpack, header_block) do
          {:ok, decoded, hpack} ->
            state = %{state | hpack: hpack}
            open_upstream_stream(state, sid, decoded, end_stream?)

          {:error, reason} ->
            Logger.warning("[H2HolderCodec] HPACK decode error: #{inspect(reason)}")
            send_inbound_goaway(state, @h2_protocol_error)
            close(state, {:hpack_error, reason})
        end
    end
  end

  defp handle_inbound_frame({:data, sid, end_stream?, payload}, state) do
    bytes = byte_size(payload)

    state =
      if bytes > 0 do
        flow = H2FlowControl.record_recv(state.flow, sid, bytes)
        state = %{state | flow: flow}
        state |> maybe_send_window_update(0) |> maybe_send_window_update(sid)
      else
        state
      end

    case Map.fetch(state.streams, sid) do
      {:ok, %{handle: handle} = entry} ->
        _ = H2ConnectionHolder.send_data(handle, payload, end_stream?)
        new_rec = Recording.capture_request_data(entry.rec, payload)
        %{state | streams: Map.put(state.streams, sid, %{entry | rec: new_rec})}

      :error ->
        # DATA on an unknown stream — likely already RST'd. Drop.
        state
    end
  end

  defp handle_inbound_frame({:rst_stream, sid, code}, state) do
    case Map.fetch(state.streams, sid) do
      {:ok, %{handle: handle}} ->
        H2ConnectionHolder.reset_stream(handle, code)
        release_stream(state, sid)

      :error ->
        state
    end
  end

  defp handle_inbound_frame({:settings, false, settings_kw}, state) do
    settings = Map.new(settings_kw)
    flow = H2FlowControl.apply_settings(state.flow, settings)
    hpack = H2HpackCodecPair.apply_settings(state.hpack, settings)
    send_inbound(state, encode_frame(0x4, 0x1, 0, <<>>))
    %{state | flow: flow, hpack: hpack}
  end

  defp handle_inbound_frame({:settings, true, _}, state), do: state

  defp handle_inbound_frame({:window_update, sid, increment}, state) do
    case H2FlowControl.apply_window_update(state.flow, sid, increment) do
      {:ok, new_flow} -> %{state | flow: new_flow}
      {:error, _} -> state
    end
  end

  defp handle_inbound_frame({:ping, false, payload}, state) do
    send_inbound(state, encode_frame(0x6, 0x1, 0, payload))
    state
  end

  defp handle_inbound_frame({:ping, true, _}, state), do: state

  defp handle_inbound_frame({:goaway, _last_id, _code, _debug}, state) do
    # Inbound peer is going away — close gracefully.
    close(state, :inbound_goaway)
  end

  defp handle_inbound_frame({:push_promise, sid, _promised_id, _block}, state) do
    # Servers send PUSH_PROMISE; clients sending it is a protocol error.
    send_inbound_rst(state, sid, @h2_protocol_error)
    state
  end

  defp handle_inbound_frame(_other, state), do: state

  ## ── stream open ────────────────────────────────────────────────────────

  defp open_upstream_stream(state, inbound_sid, decoded_headers, end_stream?) do
    # FR-016a: claim a per-tenant StreamBudget slot before allocating
    # any upstream resources. On exhaustion, RST the inbound stream
    # with REFUSED_STREAM — RFC 7540 §8.1.4 says clients SHOULD retry
    # on a fresh stream. Per-tenant adaptive limiting protects the
    # proxy under sustained load.
    case StreamBudget.claim_stream(state.tenant_id) do
      :ok ->
        do_open_upstream_stream(
          state,
          inbound_sid,
          decoded_headers,
          end_stream?,
          _claimed? = true
        )

      {:error, :budget_exhausted} ->
        Logger.debug(
          "[H2HolderCodec] StreamBudget exhausted for tenant=#{inspect(state.tenant_id)}"
        )

        send_inbound_rst(state, inbound_sid, @h2_refused_stream)
    end
  end

  defp do_open_upstream_stream(state, inbound_sid, decoded_headers, end_stream?, claimed?) do
    with {:ok, host, port, scheme} <- extract_upstream_target(decoded_headers, state),
         {:ok, holder} <-
           H2ConnectionHolder.acquire(state.tenant_id, host, port, scheme, []),
         {:ok, handle} <- H2ConnectionHolder.open_stream(holder, decoded_headers, end_stream?) do
      stream_send_window =
        Map.put(state.flow.stream_send, inbound_sid, state.flow.initial_window_size)

      flow = %{state.flow | stream_send: stream_send_window}

      url = build_request_url(scheme, host, port, decoded_headers)
      request_content_type = h2_header_value(decoded_headers, "content-type")

      rec =
        Recording.start_stream(
          request_headers: decoded_headers,
          record_id: Uniq.UUID.uuid7(),
          url: url,
          on_overflow: holder_overflow_strategy_for(state.tenant_id, url),
          threshold: BodyStorage.inline_threshold(),
          tenant_id: state.tenant_id,
          request_content_type: request_content_type
        )

      streams =
        Map.put(state.streams, inbound_sid, %{
          handle: handle,
          ref: handle.ref,
          claimed?: claimed?,
          rec: rec
        })

      stream_by_ref = Map.put(state.stream_by_ref, handle.ref, inbound_sid)

      :telemetry.execute(
        [:reactive_proxy, :streaming, :h2_holder_codec, :stream, :open],
        %{system_time: System.system_time()},
        %{
          tenant_id: state.tenant_id,
          inbound_stream_id: inbound_sid,
          upstream_stream_id: handle.upstream_stream_id,
          host: host,
          port: port,
          scheme: scheme
        }
      )

      %{
        state
        | streams: streams,
          stream_by_ref: stream_by_ref,
          flow: flow,
          streams_total: state.streams_total + 1
      }
    else
      {:error, reason} ->
        Logger.warning("[H2HolderCodec] open_upstream_stream failed: #{inspect(reason)}")
        # The claim was made but never tied to a stream record — release it now.
        if claimed?, do: StreamBudget.release_stream(state.tenant_id)
        send_inbound_rst(state, inbound_sid, h2_internal_error_for(reason))
        state
    end
  end

  defp h2_internal_error_for(:no_capacity), do: 0x7
  defp h2_internal_error_for(:goaway), do: 0x7
  defp h2_internal_error_for(_), do: @h2_internal_error

  defp extract_upstream_target(headers, state) do
    # Override (set by Http2Handler when :authority points at the proxy)
    # takes precedence — see :upstream_authority_override doc in init_state.
    # Falls back to the request's :authority pseudo-header.
    authority =
      state.upstream_authority_override ||
        Enum.find_value(headers, fn
          {":authority", v} -> v
          _ -> false
        end)

    scheme =
      headers
      |> Enum.find_value(fn
        {":scheme", v} -> v
        _ -> false
      end)
      |> normalize_scheme(state.upstream_scheme)

    case authority && parse_authority(authority, scheme) do
      {host, port} -> {:ok, host, port, scheme}
      _ -> {:error, :missing_authority}
    end
  end

  # Normalize scheme to one of `:http | :https`. Accepts atoms or
  # binaries (the `:scheme` pseudo-header arrives as a string from the
  # HPACK decoder; the `upstream_scheme` opt may also be a string when
  # threaded through from older callers like `Http2Handler`).
  defp normalize_scheme(value, default \\ :https)
  defp normalize_scheme(:http, _default), do: :http
  defp normalize_scheme(:https, _default), do: :https
  defp normalize_scheme("http", _default), do: :http
  defp normalize_scheme("https", _default), do: :https
  defp normalize_scheme(_value, :http), do: :http
  defp normalize_scheme(_value, :https), do: :https
  defp normalize_scheme(_value, "http"), do: :http
  defp normalize_scheme(_value, "https"), do: :https
  defp normalize_scheme(_value, _default), do: :https

  defp build_request_url(scheme, host, port, headers) do
    path =
      Enum.find_value(headers, "/", fn
        {":path", v} -> v
        _ -> false
      end)

    "#{scheme}://#{host}:#{port}#{path}"
  end

  defp h2_header_value(headers, name) do
    Enum.find_value(headers, fn {k, v} ->
      if String.downcase(k) == name, do: v
    end)
  end

  defp holder_overflow_strategy_for(nil, _url), do: :truncate

  defp holder_overflow_strategy_for(tenant_id, url) when is_binary(tenant_id) do
    BodyStorage.overflow_strategy_for(url, tenant_id)
  end

  defp parse_authority(authority, scheme) do
    case String.split(authority, ":", parts: 2) do
      [host, port_str] ->
        case Integer.parse(port_str) do
          {port, ""} -> {host, port}
          _ -> nil
        end

      [host] ->
        port = if scheme == :https, do: 443, else: 80
        {host, port}

      _ ->
        nil
    end
  end

  ## ── holder events (upstream → inbound) ──────────────────────────────────

  defp handle_holder_stream_event(state, ref, event) do
    case Map.fetch(state.stream_by_ref, ref) do
      {:ok, sid} -> dispatch_to_inbound(state, sid, event)
      :error -> state
    end
  end

  defp dispatch_to_inbound(state, sid, {:headers, decoded, end_stream?}) do
    case H2HpackCodecPair.encode(state.hpack, decoded) do
      {:ok, header_block, hpack} ->
        flags = end_headers_flag() ||| if(end_stream?, do: end_stream_flag(), else: 0)
        frame = encode_frame(0x1, flags, sid, header_block)
        state = %{state | hpack: hpack}
        state = send_inbound(state, frame)
        state = capture_response_headers_in_rec(state, sid, decoded)
        if end_stream?, do: release_stream(state, sid), else: state

      {:error, reason} ->
        Logger.warning("[H2HolderCodec] inbound HPACK encode failed: #{inspect(reason)}")
        state = send_inbound_rst(state, sid, @h2_internal_error)
        release_stream(state, sid)
    end
  end

  defp dispatch_to_inbound(state, sid, {:data, bytes, end_stream?}) do
    flags = if end_stream?, do: end_stream_flag(), else: 0
    frame = encode_frame(0x0, flags, sid, bytes)
    state = send_inbound(state, frame)
    state = capture_response_data_in_rec(state, sid, bytes)
    if end_stream?, do: release_stream(state, sid), else: state
  end

  defp dispatch_to_inbound(state, sid, {:trailers, decoded}) do
    case H2HpackCodecPair.encode(state.hpack, decoded) do
      {:ok, header_block, hpack} ->
        flags = end_headers_flag() ||| end_stream_flag()
        frame = encode_frame(0x1, flags, sid, header_block)
        state = %{state | hpack: hpack}
        state = send_inbound(state, frame)
        release_stream(state, sid)

      {:error, reason} ->
        Logger.warning("[H2HolderCodec] trailer encode failed: #{inspect(reason)}")
        state = send_inbound_rst(state, sid, @h2_internal_error)
        release_stream(state, sid)
    end
  end

  defp dispatch_to_inbound(state, sid, {:rst_stream, code}) do
    state = send_inbound_rst(state, sid, code)
    release_stream(state, sid)
  end

  defp dispatch_to_inbound(state, _sid, :flow_paused), do: state
  defp dispatch_to_inbound(state, _sid, :flow_resumed), do: state

  defp handle_holder_event(state, {:goaway, _last_upstream_id, code}) do
    # Forward GOAWAY to inbound peer. We use last_inbound_stream_id from
    # our perspective (highest sid we've completed). Conservative: we
    # don't aggressively close streams that map to upstream ids > last;
    # the holder already RST'd those, and the per-stream RST events
    # will arrive separately and trigger release_stream.
    last_inbound_id =
      state.streams
      |> Map.keys()
      |> case do
        [] -> 0
        ids -> Enum.max(ids)
      end

    frame = encode_frame(0x7, 0, 0, <<0::1, last_inbound_id::31, code::32>>)
    send_inbound(state, frame)
    state
  end

  defp handle_holder_event(state, {:closed, reason}) do
    # Holder closed — every active stream's caller (us) won't get any
    # more frames. Send GOAWAY to inbound and close.
    send_inbound_goaway(state, @h2_internal_error)
    close(state, {:holder_closed, reason})
  end

  defp handle_holder_event(state, {:settings_changed, _diff}), do: state

  ## ── release ────────────────────────────────────────────────────────────

  defp release_stream(state, sid) do
    case Map.pop(state.streams, sid) do
      {nil, _} ->
        state

      {stream, streams} ->
        # FR-016a: release the StreamBudget claim exactly once per
        # claimed stream. `claimed?` is set true by open_upstream_stream;
        # streams that never got a claim (e.g. cleanup paths for streams
        # we RST'd before claiming) carry false.
        if Map.get(stream, :claimed?, false) do
          :ok = StreamBudget.release_stream(state.tenant_id)
        end

        # Emit recorded exchange before dropping the stream entry.
        # No-op when no rec was attached (e.g. a release path that
        # never reached do_open_upstream_stream).
        emit_recording(state, sid, stream)

        flow = %{
          state.flow
          | stream_send: Map.delete(state.flow.stream_send, sid),
            stream_recv: Map.delete(state.flow.stream_recv, sid),
            stream_drained: Map.delete(state.flow.stream_drained, sid)
        }

        %{
          state
          | streams: streams,
            stream_by_ref: Map.delete(state.stream_by_ref, stream.ref),
            flow: flow
        }
    end
  end

  ## ── recording helpers ─────────────────────────────────────────────────

  defp capture_response_headers_in_rec(state, sid, decoded) do
    case Map.fetch(state.streams, sid) do
      {:ok, %{rec: rec} = entry} ->
        new_rec = Recording.capture_response_headers(rec, decoded)
        %{state | streams: Map.put(state.streams, sid, %{entry | rec: new_rec})}

      _ ->
        state
    end
  end

  defp capture_response_data_in_rec(state, _sid, <<>>), do: state

  defp capture_response_data_in_rec(state, sid, bytes) do
    case Map.fetch(state.streams, sid) do
      {:ok, %{rec: rec} = entry} ->
        new_rec = Recording.capture_response_data(rec, bytes)
        %{state | streams: Map.put(state.streams, sid, %{entry | rec: new_rec})}

      _ ->
        state
    end
  end

  defp emit_recording(_state, _sid, %{rec: nil}), do: :ok
  defp emit_recording(_state, _sid, stream) when not is_map_key(stream, :rec), do: :ok

  defp emit_recording(state, sid, %{rec: rec}) do
    ctx = %{
      tenant_id: state.tenant_id,
      client_ip: state.client_ip,
      inbound_connection_id: state.inbound_connection_id,
      alpn_protocol: alpn_for_entry(state.entry_point),
      stream_id: sid,
      multiplexed?: state.streams_total > 1,
      forwarding_mode_default: :byte_faithful,
      client_protocol: "HTTP/2"
    }

    Recording.emit(rec, ctx)
  end

  defp alpn_for_entry(:h2_alpn), do: "h2"
  defp alpn_for_entry(:h2c), do: nil
  defp alpn_for_entry(_), do: nil

  defp maybe_send_window_update(state, sid) do
    case H2FlowControl.window_update_to_send(state.flow, sid) do
      {:ok, increment} ->
        send_inbound(state, encode_frame(0x8, 0, sid, <<0::1, increment::31>>))

        flow =
          if sid == 0 do
            %{state.flow | connection_drained: 0}
          else
            %{state.flow | stream_drained: Map.put(state.flow.stream_drained, sid, 0)}
          end

        %{state | flow: flow}

      :no_update_needed ->
        state
    end
  end

  ## ── inbound send helpers ───────────────────────────────────────────────

  defp send_inbound(state, frame) do
    case do_send(state.inbound_socket, state.inbound_transport, frame) do
      :ok ->
        %{state | bytes_out: state.bytes_out + IO.iodata_length(frame)}

      err ->
        Logger.warning("[H2HolderCodec] inbound send failed: #{inspect(err)}")
        state
    end
  end

  defp send_inbound_rst(state, sid, code) do
    send_inbound(state, encode_frame(0x3, 0, sid, <<code::32>>))
  end

  defp send_inbound_goaway(state, code) do
    last_id =
      state.streams
      |> Map.keys()
      |> case do
        [] -> 0
        ids -> Enum.max(ids)
      end

    send_inbound(state, encode_frame(0x7, 0, 0, <<0::1, last_id::31, code::32>>))
  end

  ## ── frame encoding ─────────────────────────────────────────────────────

  defp encode_frame(type, flags, stream_id, payload) do
    length = IO.iodata_length(payload)
    [<<length::24, type::8, flags::8, 0::1, stream_id::31>>, payload]
  end

  defp end_stream_flag, do: 0x1
  defp end_headers_flag, do: 0x4

  defp h2_cancel, do: 0x8

  ## ── socket helpers ─────────────────────────────────────────────────────

  defp socket_transport(socket) when is_tuple(socket) and elem(socket, 0) == :sslsocket, do: :tls
  defp socket_transport(_), do: :tcp

  defp set_active(socket, :tls, mode), do: :ssl.setopts(socket, active: mode)
  defp set_active(socket, :tcp, mode), do: :inet.setopts(socket, active: mode)

  defp do_send(socket, :tls, data), do: :ssl.send(socket, data)
  defp do_send(socket, :tcp, data), do: :gen_tcp.send(socket, data)

  defp summary(state) do
    %{
      bytes_in: state.bytes_in,
      bytes_out: state.bytes_out,
      streams_total: state.streams_total,
      duration_us: System.monotonic_time(:microsecond) - state.start_mono,
      close_reason: state.close_reason
    }
  end
end
