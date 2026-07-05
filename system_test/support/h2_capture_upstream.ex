defmodule ReactiveProxy.SystemTest.H2CaptureUpstream do
  @moduledoc """
  Minimal HTTP/2 capture upstream for system tests that need to drive raw H2
  frame conversations with the proxy (FR-001 ALPN fidelity, FR-011 PUSH_PROMISE
  refusal, multiplex recording on the streaming path).

  Capabilities:

    * TLS + ALPN `h2` listener (default) or cleartext h2c prior-knowledge.
    * Self-signed EC cert generated per call (CN configurable; default
      "localhost"). The system-test tenant must include the CN in
      `ssl_skip_verification_hostnames`.
    * Reads the 24-byte HTTP/2 connection preface, exchanges SETTINGS,
      auto-ACKs the peer's SETTINGS, answers PING.
    * Sends a generous initial `INITIAL_WINDOW_SIZE` and connection-level
      `WINDOW_UPDATE` so large request bodies (256 KB+) flow without
      flow-control stalls.
    * Reuses the proxy's own `H2FrameRouter` for inbound frame parsing
      so we exercise the same code path the proxy uses on its side.
    * Decodes header blocks via HPAX (with CONTINUATION joining).
    * Per accepted connection, captures one entry per stream:
        `%{stream_id, headers, header_order, data, trailers,
           ended?, trailer_order}`
    * Auto-responds with `200 OK` + END_STREAM on each request's
      end-of-stream (configurable shape; auto_respond: false disables).
    * Optionally injects a PUSH_PROMISE for a configured stream id after
      its request HEADERS arrive — used by the PUSH_PROMISE refusal tests.
      The capture continues to record proxy → upstream frames (notably
      RST_STREAM for the promised id).

  Returns from the task:

      %{
        streams: [%{...} ...],         # ordered by stream_id ascending
        frames: [{type_atom, ...} ...] # raw decoded frames received, in order
        settings_received: keyword() | nil,
        error: nil | term()
      }

  Stop conditions for the task (whichever fires first):

    * `n_streams` streams reached `end_stream?` AND, when push-promise injection
      is configured, a RST_STREAM has been observed for the promised id.
    * Peer (proxy) closed the connection.
    * Idle-timeout (no bytes for `idle_timeout` ms after at least one frame).
  """

  import Bitwise, only: [bor: 2]

  alias ReactiveProxy.Proxy.Streaming.H2FrameRouter

  @preface "PRI * HTTP/2.0\r\n\r\nSM\r\n\r\n"

  @data 0x0
  @headers 0x1
  @settings 0x4
  @push_promise 0x5
  @ping 0x6
  @window_update 0x8

  @flag_ack 0x1
  @flag_end_stream 0x1
  @flag_end_headers 0x4

  @setting_initial_window_size 0x4
  @setting_max_frame_size 0x5

  @big_window 16_777_215
  @big_max_frame 16_384

  @default_response %{status: 200, headers: [], body: <<>>, end_stream: true}

  @doc """
  Start the capture upstream. Returns `{port, task}`.

  Options:

    * `:tls` (default `true`) — TLS+ALPN h2 vs cleartext h2c.
    * `:cn` (default `"localhost"`) — self-signed cert CN/SAN.
    * `:n_streams` (default `1`) — capture this many END_STREAM-terminated
      streams before resolving (or until the peer closes / idle-timeouts).
    * `:auto_respond` (default `true`).
    * `:auto_response` (default `200 OK` END_STREAM, empty body).
    * `:push_promise` (default `nil`) — `%{after_stream: pos_integer,
      promised_stream_id: pos_integer, promised_headers: [{name, value} ...]}`.
      When set, after the named stream's request headers arrive, send a
      PUSH_PROMISE referencing it and recording the promised_id. The
      auto-response on the originating stream still fires.
    * `:accept_timeout` (default `10_000`).
    * `:idle_timeout` (default `5_000`) — applied between frames.
    * `:hpack_table_size` (default `4096`).
  """
  @spec start(keyword()) :: {pos_integer(), Task.t()}
  def start(opts \\ []) do
    tls? = Keyword.get(opts, :tls, true)
    cn = Keyword.get(opts, :cn, "localhost")

    cfg = %{
      n_streams: Keyword.get(opts, :n_streams, 1),
      auto_respond: Keyword.get(opts, :auto_respond, true),
      auto_response: Map.merge(@default_response, Keyword.get(opts, :auto_response, %{})),
      push_promise: Keyword.get(opts, :push_promise, nil),
      accept_timeout: Keyword.get(opts, :accept_timeout, 10_000),
      idle_timeout: Keyword.get(opts, :idle_timeout, 5_000),
      hpack_table_size: Keyword.get(opts, :hpack_table_size, 4_096)
    }

    {transport, listen, port} = open_listen(tls?, cn)

    parent = self()
    ref = make_ref()

    task =
      Task.async(fn ->
        send(parent, {ref, :listening})
        run(transport, listen, cfg)
      end)

    receive do
      {^ref, :listening} -> :ok
    after
      1_000 -> :ok
    end

    {port, task}
  end

  # ────────────────────────────────────────────────────────────────────
  # Listener
  # ────────────────────────────────────────────────────────────────────

  defp open_listen(true, cn) do
    {cert_der, key_entry} = self_signed_cert(cn)

    {:ok, listen} =
      :ssl.listen(0, [
        :binary,
        {:active, false},
        {:reuseaddr, true},
        {:ip, {127, 0, 0, 1}},
        {:cert, cert_der},
        {:key, key_entry},
        {:alpn_preferred_protocols, ["h2"]}
      ])

    {:ok, {_ip, port}} = :ssl.sockname(listen)
    {:ssl, listen, port}
  end

  defp open_listen(false, _cn) do
    {:ok, listen} =
      :gen_tcp.listen(0, [
        :binary,
        active: false,
        reuseaddr: true,
        ip: {127, 0, 0, 1}
      ])

    {:ok, port} = :inet.port(listen)
    {:gen_tcp, listen, port}
  end

  defp run(:ssl, listen, cfg) do
    result =
      with {:ok, raw} <- :ssl.transport_accept(listen, cfg.accept_timeout),
           {:ok, sock} <- :ssl.handshake(raw, [], 5_000) do
        do_serve({:ssl, sock}, cfg)
      else
        err -> empty_result({:accept_failed, err})
      end

    :ssl.close(listen)
    result
  end

  defp run(:gen_tcp, listen, cfg) do
    result =
      case :gen_tcp.accept(listen, cfg.accept_timeout) do
        {:ok, sock} ->
          do_serve({:gen_tcp, sock}, cfg)

        err ->
          empty_result({:accept_failed, err})
      end

    :gen_tcp.close(listen)
    result
  end

  defp do_serve({_mod, raw_sock} = sock, cfg) do
    result =
      try do
        serve(sock, cfg)
      rescue
        e -> empty_result({:capture_failed, e, __STACKTRACE__})
      end

    sock_close(sock, raw_sock)
    result
  end

  defp sock_close({:ssl, _}, sock), do: :ssl.close(sock)
  defp sock_close({:gen_tcp, _}, sock), do: :gen_tcp.close(sock)

  defp empty_result(err) do
    %{streams: [], frames: [], settings_received: nil, error: err}
  end

  # ────────────────────────────────────────────────────────────────────
  # Connection serve loop
  # ────────────────────────────────────────────────────────────────────

  defp serve(sock, cfg) do
    case recv_exact(sock, byte_size(@preface), 5_000) do
      {:ok, @preface} ->
        :ok =
          sock_send(
            sock,
            encode_settings([
              {@setting_initial_window_size, @big_window},
              {@setting_max_frame_size, @big_max_frame}
            ])
          )

        # Boost connection-level inbound window to ~16 MB.
        :ok = sock_send(sock, encode_window_update(0, 16 * 1024 * 1024))

        state = %{
          sock: sock,
          cfg: cfg,
          router: H2FrameRouter.new(),
          decoder: HPAX.new(cfg.hpack_table_size),
          encoder: HPAX.new(cfg.hpack_table_size),
          streams: %{},
          header_acc: %{},
          frames: [],
          settings_received: nil,
          completed_streams: 0,
          push_promise_done?: false,
          rst_seen_for_promised?: cfg.push_promise == nil
        }

        loop(state)

      {:ok, other} ->
        empty_result({:bad_preface, other})

      err ->
        empty_result({:preface_recv_failed, err})
    end
  end

  defp loop(state) do
    cond do
      done?(state) ->
        finish(state)

      true ->
        case sock_recv_any(state.sock, state.cfg.idle_timeout) do
          {:ok, bytes} ->
            case H2FrameRouter.feed(state.router, bytes) do
              {:ok, frames, router1} ->
                state = %{state | router: router1}
                state = Enum.reduce(frames, state, &handle_frame/2)
                loop(state)

              {:error, reason} ->
                finish(%{state | frames: state.frames ++ [{:parse_error, reason}]})
            end

          {:error, :closed} ->
            finish(state)

          {:error, :timeout} ->
            finish(state)

          {:error, reason} ->
            finish(%{state | frames: state.frames ++ [{:recv_error, reason}]})
        end
    end
  end

  defp done?(state) do
    state.completed_streams >= state.cfg.n_streams and state.rst_seen_for_promised?
  end

  defp finish(state) do
    streams =
      state.streams
      |> Map.values()
      |> Enum.sort_by(& &1.stream_id)

    %{
      streams: streams,
      frames: state.frames,
      settings_received: state.settings_received,
      error: nil
    }
  end

  # ────────────────────────────────────────────────────────────────────
  # Frame handlers
  # ────────────────────────────────────────────────────────────────────

  defp handle_frame({:settings, true, _}, state) do
    %{state | frames: state.frames ++ [{:settings_ack}]}
  end

  defp handle_frame({:settings, false, kw}, state) do
    :ok = sock_send(state.sock, encode_settings_ack())

    %{
      state
      | settings_received: kw,
        frames: state.frames ++ [{:settings, kw}]
    }
  end

  defp handle_frame({:ping, true, _}, state),
    do: %{state | frames: state.frames ++ [{:ping_ack}]}

  defp handle_frame({:ping, false, payload}, state) do
    :ok = sock_send(state.sock, encode_ping_ack(payload))
    %{state | frames: state.frames ++ [{:ping, payload}]}
  end

  defp handle_frame({:window_update, sid, inc}, state) do
    %{state | frames: state.frames ++ [{:window_update, sid, inc}]}
  end

  defp handle_frame({:rst_stream, sid, code}, state) do
    rst_for_promised? =
      case state.cfg.push_promise do
        %{promised_stream_id: ^sid} -> true
        _ -> state.rst_seen_for_promised?
      end

    %{
      state
      | frames: state.frames ++ [{:rst_stream, sid, code}],
        rst_seen_for_promised?: rst_for_promised?
    }
  end

  defp handle_frame({:goaway, last, code, debug}, state) do
    %{state | frames: state.frames ++ [{:goaway, last, code, debug}]}
  end

  defp handle_frame({:headers, sid, end_stream?, end_headers?, block}, state) do
    state = %{state | frames: state.frames ++ [{:headers, sid, end_stream?, end_headers?}]}

    if end_headers? do
      finalize_header_block(state, sid, end_stream?, block)
    else
      Map.update!(state, :header_acc, &Map.put(&1, sid, {[block], end_stream?, :headers}))
    end
  end

  defp handle_frame({:continuation, sid, end_headers?, block}, state) do
    state = %{state | frames: state.frames ++ [{:continuation, sid, end_headers?}]}

    case Map.get(state.header_acc, sid) do
      {acc, end_stream?, kind} ->
        acc = acc ++ [block]

        if end_headers? do
          full = IO.iodata_to_binary(acc)
          state = Map.update!(state, :header_acc, &Map.delete(&1, sid))

          case kind do
            :headers -> finalize_header_block(state, sid, end_stream?, full)
            :trailers -> finalize_trailer_block(state, sid, full)
          end
        else
          Map.update!(state, :header_acc, &Map.put(&1, sid, {acc, end_stream?, kind}))
        end

      nil ->
        # Spurious CONTINUATION — ignore.
        state
    end
  end

  defp handle_frame({:data, sid, end_stream?, payload, _flow_size}, state) do
    state =
      %{state | frames: state.frames ++ [{:data, sid, end_stream?, byte_size(payload)}]}
      |> update_stream(sid, fn s -> %{s | data: s.data <> payload} end)

    # Keep the proxy's outbound flow control fed for the next chunk.
    state =
      if byte_size(payload) > 0 do
        :ok = sock_send(state.sock, encode_window_update(0, byte_size(payload)))
        :ok = sock_send(state.sock, encode_window_update(sid, byte_size(payload)))
        state
      else
        state
      end

    if end_stream? do
      mark_end_stream(state, sid)
    else
      state
    end
  end

  defp handle_frame(_other, state), do: state

  # ────────────────────────────────────────────────────────────────────
  # HEADERS / trailer block finalization
  # ────────────────────────────────────────────────────────────────────

  defp finalize_header_block(state, sid, end_stream?, block) do
    case HPAX.decode(block, state.decoder) do
      {:ok, decoded, decoder1} ->
        state = %{state | decoder: decoder1}

        is_trailer? = Map.has_key?(state.streams, sid)

        if is_trailer? do
          finalize_trailer_block_decoded(state, sid, decoded, end_stream?)
        else
          state =
            update_stream(state, sid, fn s ->
              %{
                s
                | headers: Enum.into(decoded, %{}),
                  header_order: Enum.map(decoded, fn {k, _} -> k end)
              }
            end)

          state = maybe_inject_push_promise(state, sid)

          if end_stream? do
            mark_end_stream(state, sid)
          else
            state
          end
        end

      {:error, _reason} ->
        state
    end
  end

  defp finalize_trailer_block(state, sid, block) do
    case HPAX.decode(block, state.decoder) do
      {:ok, decoded, decoder1} ->
        finalize_trailer_block_decoded(%{state | decoder: decoder1}, sid, decoded, true)

      {:error, _} ->
        state
    end
  end

  defp finalize_trailer_block_decoded(state, sid, decoded, end_stream?) do
    state =
      update_stream(state, sid, fn s ->
        %{
          s
          | trailers: Enum.into(decoded, %{}),
            trailer_order: Enum.map(decoded, fn {k, _} -> k end)
        }
      end)

    if end_stream?, do: mark_end_stream(state, sid), else: state
  end

  # ────────────────────────────────────────────────────────────────────
  # Stream bookkeeping
  # ────────────────────────────────────────────────────────────────────

  defp update_stream(state, sid, fun) do
    streams =
      Map.update(
        state.streams,
        sid,
        fun.(new_stream(sid)),
        fun
      )

    %{state | streams: streams}
  end

  defp new_stream(sid) do
    %{
      stream_id: sid,
      headers: %{},
      header_order: [],
      data: <<>>,
      trailers: nil,
      trailer_order: [],
      ended?: false
    }
  end

  defp mark_end_stream(state, sid) do
    state =
      update_stream(state, sid, fn s ->
        if s.ended?, do: s, else: %{s | ended?: true}
      end)

    was_ended? = Map.get(state.streams, sid).ended?

    state =
      if was_ended? and state.cfg.auto_respond and rem(sid, 2) == 1 do
        send_auto_response(state, sid)
      else
        state
      end

    bump_completed(state)
  end

  defp bump_completed(state) do
    completed =
      state.streams
      |> Map.values()
      |> Enum.count(fn s -> s.ended? and rem(s.stream_id, 2) == 1 end)

    %{state | completed_streams: completed}
  end

  defp send_auto_response(state, sid) do
    resp = state.cfg.auto_response

    response_headers =
      [{":status", to_string(resp.status)} | Enum.map(resp.headers, fn {k, v} -> {k, v} end)]

    {block, encoder1} = HPAX.encode(:store, response_headers, state.encoder)

    state = %{state | encoder: encoder1}

    end_stream_only_headers? = resp.body == <<>> and resp.end_stream
    flags = bor(@flag_end_headers, if(end_stream_only_headers?, do: @flag_end_stream, else: 0))
    :ok = sock_send(state.sock, encode_frame(@headers, flags, sid, block))

    if resp.body != <<>> do
      data_flags = if resp.end_stream, do: @flag_end_stream, else: 0
      :ok = sock_send(state.sock, encode_frame(@data, data_flags, sid, resp.body))
    end

    state
  end

  defp maybe_inject_push_promise(state, sid) do
    case state.cfg.push_promise do
      %{after_stream: ^sid} = pp when not state.push_promise_done? ->
        do_inject_push_promise(state, sid, pp)

      _ ->
        state
    end
  end

  defp do_inject_push_promise(state, associated_sid, %{
         promised_stream_id: promised_id,
         promised_headers: headers
       }) do
    {block, encoder1} = HPAX.encode(:store, headers, state.encoder)
    bin_block = IO.iodata_to_binary(block)

    # PUSH_PROMISE payload: R(1) | promised_stream_id(31) | header_block
    payload = <<0::1, promised_id::31, bin_block::binary>>
    :ok = sock_send(state.sock, encode_frame(@push_promise, @flag_end_headers, associated_sid, payload))

    %{state | encoder: encoder1, push_promise_done?: true}
  end

  # ────────────────────────────────────────────────────────────────────
  # Frame encoders
  # ────────────────────────────────────────────────────────────────────

  defp encode_frame(type, flags, sid, payload) do
    bin = IO.iodata_to_binary(payload)
    <<byte_size(bin)::24, type::8, flags::8, 0::1, sid::31, bin::binary>>
  end

  defp encode_settings(pairs) do
    payload =
      pairs
      |> Enum.map(fn {id, value} -> <<id::16, value::32>> end)
      |> IO.iodata_to_binary()

    encode_frame(@settings, 0, 0, payload)
  end

  defp encode_settings_ack do
    encode_frame(@settings, @flag_ack, 0, <<>>)
  end

  defp encode_ping_ack(payload) do
    encode_frame(@ping, @flag_ack, 0, payload)
  end

  defp encode_window_update(sid, inc) when inc > 0 do
    encode_frame(@window_update, 0, sid, <<0::1, inc::31>>)
  end

  defp encode_window_update(_sid, _inc), do: <<>>

  # ────────────────────────────────────────────────────────────────────
  # Socket I/O
  # ────────────────────────────────────────────────────────────────────

  defp sock_send(_sock, <<>>), do: :ok
  defp sock_send({:ssl, sock}, data), do: :ssl.send(sock, data)
  defp sock_send({:gen_tcp, sock}, data), do: :gen_tcp.send(sock, data)

  defp sock_recv_any({:ssl, sock}, timeout), do: :ssl.recv(sock, 0, timeout)
  defp sock_recv_any({:gen_tcp, sock}, timeout), do: :gen_tcp.recv(sock, 0, timeout)

  defp recv_exact({:ssl, sock}, n, timeout), do: :ssl.recv(sock, n, timeout)
  defp recv_exact({:gen_tcp, sock}, n, timeout), do: :gen_tcp.recv(sock, n, timeout)

  # ────────────────────────────────────────────────────────────────────
  # Self-signed cert helper
  # ────────────────────────────────────────────────────────────────────

  defp self_signed_cert(cn) do
    key = X509.PrivateKey.new_ec(:secp256r1)

    cert =
      X509.Certificate.self_signed(key, "/CN=#{cn}",
        validity: 365,
        extensions: [
          subject_alt_name: X509.Certificate.Extension.subject_alt_name([cn, "127.0.0.1"])
        ]
      )

    {X509.Certificate.to_der(cert), {:ECPrivateKey, X509.PrivateKey.to_der(key)}}
  end
end
