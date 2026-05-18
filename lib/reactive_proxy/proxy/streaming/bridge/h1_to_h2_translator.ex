defmodule ReactiveProxy.Proxy.Streaming.Bridge.H1ToH2Translator do
  @moduledoc """
  Translate one bridged exchange from an inbound HTTP/1.1 connection to an
  outbound HTTP/2 stream and back. Symmetric inverse of `H2ToH1Translator`.

  ## Process model

  The translator runs in its own process. The caller (H1 codec) hands over:

    * The inbound H1 socket (ownership transferred via
      `:gen_tcp.controlling_process/2` before start)
    * The parsed request line + decoded H1 headers
    * The pre-read request body (if any) — the codec already consumed it
      from the socket before deciding the route. For chunked / streaming
      requests, the caller can use `feed_request_body/3` to push more
      chunks; for the simple length-framed case the body fits in one feed.

  The translator then:

    1. Acquires an outbound H2 connection via `H2ConnectionHolder.acquire/4`
    2. Opens a stream with the translated H2 HEADERS
    3. Writes the request body as H2 DATA frames
    4. Receives `{:h2_stream, ref, event}` messages from the holder
    5. Translates them back to H1 response bytes on the inbound socket
    6. On end_stream both ways, exits cleanly

  See `specs/024-streaming-bridging/contracts/h1-to-h2-translator.md`.
  """

  require Logger

  alias ReactiveProxy.Proxy.Streaming.H2ConnectionHolder
  alias ReactiveProxy.Proxy.Streaming.Bridge.{HeaderTranslator, TrailerTranslator}

  ## ── public API ─────────────────────────────────────────────────────────

  @type request_line :: {method :: String.t(), target :: String.t(), version :: String.t()}

  @type handle :: %{pid: pid(), ref: reference()}

  @doc """
  Start a translator for one H1→H2 bridged exchange.

  Arguments:
    * `inbound_socket` — already-owned-by-caller H1 socket (`:gen_tcp` or `:ssl`)
    * `request_line` — `{method, target, version}` parsed from the H1 request
    * `h1_request_headers` — the H1 header list (with `Host`)
    * `target` — `{host, port, scheme}` for the upstream H2 connection
    * `opts`:
        * `:tenant_id`
        * `:owner_pid` — pid that owns the inbound socket; receives translator
          completion notifications (default: caller)
        * `:request_body` — pre-read body bytes if already consumed (default `<<>>`)
        * `:request_end_stream?` — whether request is complete after request_body
        * `:transport` — `:tcp` (default) or `:tls` — controls socket write
  """
  @spec start(
          inbound_socket :: term(),
          request_line(),
          [{String.t(), String.t()}],
          {String.t(), pos_integer(), :http | :https},
          keyword()
        ) :: {:ok, handle()} | {:error, term()}
  def start(inbound_socket, request_line, h1_request_headers, {host, port, scheme}, opts) do
    tenant_id = Keyword.get(opts, :tenant_id)
    owner_pid = Keyword.get(opts, :owner_pid, self())
    request_body = Keyword.get(opts, :request_body, <<>>)
    request_end_stream? = Keyword.get(opts, :request_end_stream?, true)
    transport = Keyword.get(opts, :transport, :tcp)

    decoded_h2_headers = HeaderTranslator.h1_to_h2(request_line, h1_request_headers, scheme)
    end_stream_on_headers? = request_end_stream? and byte_size(request_body) == 0

    parent = self()
    init_ref = make_ref()

    # Spawn FIRST so that acquire/open_stream run inside the translator
    # process — H2ConnectionHolder dispatches `{:h2_stream, ref, _}` events
    # to whichever pid called open_stream, so it must be the loop owner.
    pid =
      spawn_link(fn ->
        case H2ConnectionHolder.acquire(tenant_id, host, port, scheme) do
          {:ok, holder} ->
            case H2ConnectionHolder.open_stream(
                   holder,
                   decoded_h2_headers,
                   end_stream_on_headers?
                 ) do
              {:ok, stream_handle} ->
                send(parent, {init_ref, {:ok, %{pid: self(), ref: stream_handle.ref}}})

                state = %{
                  ref: stream_handle.ref,
                  owner_pid: owner_pid,
                  inbound_socket: inbound_socket,
                  transport: transport,
                  stream_handle: stream_handle,
                  request_line: request_line,
                  h1_request_headers: h1_request_headers,
                  response_framing: :unset,
                  response_status: nil,
                  # Captured upstream response info, signaled back to the
                  # owner via `:exchange_done` so the forwarder can emit
                  # an `http_exchanges` row with the correct
                  # `protocol_version = HTTP/2` plus response headers and
                  # body size. Without this the bridge produces a working
                  # response on the wire but leaves no recorder row.
                  response_h2_headers: [],
                  response_h2_trailers: [],
                  response_body_size: 0,
                  response_done?: false,
                  request_done?: end_stream_on_headers?
                }

                # If caller already buffered a body, feed it now before
                # entering the receive loop.
                state =
                  if byte_size(request_body) > 0 do
                    forward_request_body(state, request_body, request_end_stream?)
                  else
                    state
                  end

                run(state)

              {:error, reason} ->
                send(parent, {init_ref, {:error, {:open_stream_failed, reason}}})
            end

          {:error, reason} ->
            send(parent, {init_ref, {:error, {:holder_acquire_failed, reason}}})
        end
      end)

    receive do
      {^init_ref, {:ok, handle}} -> {:ok, handle}
      {^init_ref, {:error, _} = err} -> err
    after
      2_000 ->
        Process.exit(pid, :kill)
        {:error, :translator_start_timeout}
    end
  end

  @doc "Push an additional H1 request body chunk to the outbound H2 DATA."
  @spec feed_body(handle(), binary(), boolean()) :: :ok
  def feed_body(%{pid: pid}, bytes, end_stream?) do
    send(pid, {:feed_body, bytes, end_stream?})
    :ok
  end

  @doc "Push H1 chunked trailers to the outbound H2 trailing HEADERS."
  @spec feed_trailers(handle(), [{String.t(), String.t()}]) :: :ok
  def feed_trailers(%{pid: pid}, h1_trailers) do
    send(pid, {:feed_trailers, h1_trailers})
    :ok
  end

  @doc "Abort the bridged exchange (e.g. inbound socket closed mid-stream)."
  @spec abort(handle(), term()) :: :ok
  def abort(%{pid: pid}, reason) do
    send(pid, {:abort, reason})
    :ok
  end

  ## ── translator loop ────────────────────────────────────────────────────

  defp run(state) do
    loop(state)
  end

  defp loop(%{response_done?: true, request_done?: true} = state) do
    finalize(state, :complete)
  end

  defp loop(state) do
    receive do
      {:feed_body, bytes, end_stream?} ->
        loop(forward_request_body(state, bytes, end_stream?))

      {:feed_trailers, h1_trailers} ->
        loop(forward_request_trailers(state, h1_trailers))

      {:h2_stream, ref, event} when ref == state.ref ->
        loop(handle_outbound_event(state, event))

      {:abort, reason} ->
        finalize(state, {:aborted, reason})
    after
      60_000 ->
        Logger.warning(
          "[H1ToH2Translator] idle_timeout response_done?=#{state.response_done?} " <>
            "request_done?=#{state.request_done?}"
        )

        finalize(state, :idle_timeout)
    end
  end

  defp forward_request_body(%{request_done?: true} = state, _bytes, _end?), do: state

  defp forward_request_body(state, bytes, end_stream?) do
    case H2ConnectionHolder.send_data(state.stream_handle, bytes, end_stream?) do
      :ok ->
        %{state | request_done?: end_stream?}

      {:error, reason} ->
        Logger.warning("[H1ToH2Translator] outbound send_data failed: #{inspect(reason)}")
        %{state | request_done?: true}
    end
  end

  defp forward_request_trailers(state, h1_trailers) do
    h2_trailers = TrailerTranslator.chunked_trailers_to_h2(h1_trailers)
    _ = H2ConnectionHolder.send_trailers(state.stream_handle, h2_trailers)
    %{state | request_done?: true}
  end

  ## ── handle outbound H2 events → write H1 to inbound socket ───────────

  defp handle_outbound_event(state, {:headers, decoded_h2_headers, end_stream?}) do
    {status, h1_headers} = HeaderTranslator.response_h2_to_h1(decoded_h2_headers)
    framing = decide_response_framing(status, h1_headers, end_stream?)
    response_line = "HTTP/1.1 #{status} #{reason_phrase(status)}\r\n"
    state = %{state | response_h2_headers: decoded_h2_headers}

    h1_headers_out =
      case framing do
        :no_body ->
          h1_headers

        :content_length ->
          h1_headers

        :chunked ->
          # Add Transfer-Encoding: chunked if not already present.
          if Enum.any?(h1_headers, fn {k, _} -> String.downcase(k) == "transfer-encoding" end) do
            h1_headers
          else
            h1_headers ++ [{"transfer-encoding", "chunked"}]
          end
      end

    head_iodata = [response_line, serialize_h1_headers(h1_headers_out), "\r\n"]
    _ = inbound_send(state, IO.iodata_to_binary(head_iodata))

    state = %{state | response_framing: framing, response_status: status}

    if end_stream? do
      maybe_send_chunked_terminator(state, nil)
      %{state | response_done?: true}
    else
      state
    end
  end

  defp handle_outbound_event(state, {:data, bytes, end_stream?}) do
    case state.response_framing do
      :chunked when byte_size(bytes) > 0 ->
        size_hex = Integer.to_string(byte_size(bytes), 16)
        _ = inbound_send(state, [size_hex, "\r\n", bytes, "\r\n"])

      :content_length when byte_size(bytes) > 0 ->
        _ = inbound_send(state, bytes)

      _ ->
        :ok
    end

    state = %{state | response_body_size: state.response_body_size + byte_size(bytes)}

    if end_stream? do
      maybe_send_chunked_terminator(state, nil)
      %{state | response_done?: true}
    else
      state
    end
  end

  defp handle_outbound_event(state, {:trailers, decoded_trailers}) do
    case state.response_framing do
      :chunked ->
        h1_trailers = TrailerTranslator.h2_trailers_to_chunked(decoded_trailers)
        maybe_send_chunked_terminator(state, h1_trailers)

      _ ->
        Logger.debug(
          "[H1ToH2Translator] H2 response trailers received but framing is " <>
            "#{inspect(state.response_framing)}; trailers dropped (HTTP/1.1 " <>
            "cannot convey trailers without chunked encoding)"
        )
    end

    %{state | response_done?: true, response_h2_trailers: decoded_trailers}
  end

  defp handle_outbound_event(state, {:rst_stream, _code}) do
    %{state | response_done?: true, request_done?: true}
  end

  # T045: H2 holder backpressure events. Forward to the inbound-side
  # owner (the H1PoolForwarder) so it can suspend / resume reads on
  # the inbound socket. The translator itself does nothing — its
  # `forward_request_body` already returns :ok even when the holder
  # buffers internally, but unbounded buffering is a memory risk.
  defp handle_outbound_event(state, :flow_paused) do
    send(state.owner_pid, {:h1_to_h2_translator, state.ref, :flow_paused})
    state
  end

  defp handle_outbound_event(state, :flow_resumed) do
    send(state.owner_pid, {:h1_to_h2_translator, state.ref, :flow_resumed})
    state
  end

  defp handle_outbound_event(state, _other), do: state

  defp maybe_send_chunked_terminator(%{response_framing: :chunked} = state, nil) do
    _ = inbound_send(state, "0\r\n\r\n")
    :ok
  end

  defp maybe_send_chunked_terminator(%{response_framing: :chunked} = state, h1_trailers)
       when is_list(h1_trailers) do
    iodata = ["0\r\n", serialize_h1_headers(h1_trailers), "\r\n"]
    _ = inbound_send(state, IO.iodata_to_binary(iodata))
    :ok
  end

  defp maybe_send_chunked_terminator(_state, _), do: :ok

  ## ── helpers ────────────────────────────────────────────────────────────

  defp decide_response_framing(status, _h1_headers, true) when status in [204, 304], do: :no_body

  defp decide_response_framing(status, _h1_headers, true) when status in 100..199, do: :no_body

  defp decide_response_framing(_status, h1_headers, _end?) do
    if Enum.any?(h1_headers, fn {k, _} -> String.downcase(k) == "content-length" end) do
      :content_length
    else
      :chunked
    end
  end

  defp inbound_send(%{inbound_socket: socket, transport: :tls}, bytes),
    do: :ssl.send(socket, bytes)

  defp inbound_send(%{inbound_socket: socket}, bytes), do: :gen_tcp.send(socket, bytes)

  defp serialize_h1_headers(headers) do
    Enum.map(headers, fn {k, v} -> [k, ": ", v, "\r\n"] end)
  end

  defp finalize(state, reason) do
    summary = %{
      status: state.response_status,
      response_h2_headers: state.response_h2_headers,
      response_h2_trailers: state.response_h2_trailers,
      response_body_size: state.response_body_size,
      reason: reason
    }

    send(
      state.owner_pid,
      {:h1_to_h2_translator, state.ref, {:exchange_done, summary}}
    )

    :ok
  end

  ## ── reason phrase mapping ──────────────────────────────────────────────

  defp reason_phrase(200), do: "OK"
  defp reason_phrase(201), do: "Created"
  defp reason_phrase(202), do: "Accepted"
  defp reason_phrase(204), do: "No Content"
  defp reason_phrase(206), do: "Partial Content"
  defp reason_phrase(301), do: "Moved Permanently"
  defp reason_phrase(302), do: "Found"
  defp reason_phrase(304), do: "Not Modified"
  defp reason_phrase(307), do: "Temporary Redirect"
  defp reason_phrase(308), do: "Permanent Redirect"
  defp reason_phrase(400), do: "Bad Request"
  defp reason_phrase(401), do: "Unauthorized"
  defp reason_phrase(403), do: "Forbidden"
  defp reason_phrase(404), do: "Not Found"
  defp reason_phrase(405), do: "Method Not Allowed"
  defp reason_phrase(409), do: "Conflict"
  defp reason_phrase(410), do: "Gone"
  defp reason_phrase(429), do: "Too Many Requests"
  defp reason_phrase(500), do: "Internal Server Error"
  defp reason_phrase(502), do: "Bad Gateway"
  defp reason_phrase(503), do: "Service Unavailable"
  defp reason_phrase(504), do: "Gateway Timeout"
  defp reason_phrase(_), do: "Status"
end
