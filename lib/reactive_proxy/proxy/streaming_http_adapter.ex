defmodule ReactiveProxy.Proxy.StreamingHttpAdapter do
  @moduledoc """
  Drop-in replacement for `ReactiveProxy.Proxy.HttpClientAdapter`, but
  dispatches through the streaming substrate (`H1ConnectionPool` /
  `H2ConnectionHolder`) instead of `MintPoolHttpClient`.

  Built incrementally for feature 024 Phase E, tasks T067 + T068
  ("call-site migration"). The adapter exists so the three legacy
  upstream-call sites (`http2_handler.ex:5059`,
  `http_proxy_server.ex:7872`, `:7923`) can swap their `Mint`-backed
  client for one that uses the streaming-native upstream substrate —
  closing the gap that Phase E (Block 3) needs in order to delete
  `mint_pool_http_client.ex` and friends.

  ## Status of this module

  This file ships in three commits:

    * **A.1** — sync `request/5` for HTTP/1.1 outbound only.
    * **A.2 (this commit)** — sync `request/5` for HTTP/2 outbound
      via `H2ConnectionHolder` per-stream drain loop.
    * **A.3** — `request_async/5`, matching the
      `{:streaming_response, ref, ...}` message contract of the
      legacy `MintPoolHttpClient.request_async/5`.

  Recording: the streaming substrate already writes outbound
  connection rows (`H1Connection` → `pool_type: :streaming_h1_pool`;
  `H2ConnectionHolder` → `pool_type: :streaming_h2_holder`). Exchange
  rows are written by the inbound handlers using the adapter's
  return value; the adapter itself does not record exchanges.

  Retry: out of scope for the first cut. The legacy `:safe` retry
  semantics will land in a follow-up commit; T071's baseline
  comparison enumerates the test set that depends on retries.
  """

  require Logger

  alias ReactiveProxy.Proxy.Response

  alias ReactiveProxy.Proxy.Streaming.{
    H1Connection,
    H1ConnectionPool,
    H1OnlyCache,
    H2ConnectionHolder
  }

  alias ReactiveProxy.Settings

  @default_timeout_ms 60_000

  @type method :: atom() | String.t()
  @type header_kv :: {String.t(), String.t()}
  @type headers_in :: [header_kv()] | %{String.t() => String.t() | [String.t()]}
  @type result :: {:ok, Response.t()} | {:error, term()}

  @doc """
  Issue a synchronous upstream HTTP request and collect the full
  response into a `%Response{}`. Mirrors `HttpClientAdapter.request/5`.

  ## Options (subset honored in A.1)

    * `:tenant_id` — defaults to `"default"`. Threaded through to the
      `H1ConnectionPool.acquire/5` registry key.
    * `:timeout` — overall response timeout in ms; defaults to 60_000.
    * `:protocol_preference` — `:http1` (default, also `:auto`) and
      `:http2` honored.
    * `:connect_timeout_ms`, `:tls_opts`, `:size` — passed through to
      `H1ConnectionPool.acquire/5` on first connection.
  """
  @spec request(method(), String.t(), headers_in(), iodata() | nil, keyword()) :: result()
  def request(method, url, headers, body, opts \\ []) do
    uri = URI.parse(url)
    scheme = parse_scheme(uri.scheme)
    host = uri.host
    port = uri.port || default_port(scheme)
    path = build_path(uri)
    tenant_id = Keyword.get(opts, :tenant_id, "default")
    timeout = Keyword.get(opts, :timeout, @default_timeout_ms)
    proto_pref = resolve_protocol_preference(opts, tenant_id)

    cond do
      is_nil(host) ->
        {:error, :invalid_url}

      proto_pref == :http1 ->
        h1_request(tenant_id, scheme, host, port, path, method, headers, body, opts, timeout)

      proto_pref in [:http2, :auto] ->
        # `:auto` resolves to h2 first; the h2_request fallback handles
        # ALPN no_application_protocol (TLS) and h2c handshake failures
        # (cleartext) by falling back to H1, matching
        # MintPoolHttpClient's `:auto` semantics.
        #
        # Negative cache: when this upstream recently failed the H2
        # handshake, skip the doomed TLS/h2c probe entirely and go
        # straight to the H1 pool. The H1-only entry expires after its
        # TTL, so the upstream gets re-probed periodically. Consulted
        # for explicit `:http2` too — the streaming fallback on this
        # path is unconditional (no `http2_fallback_to_http1` gating,
        # same as the ALPN-fallback branch in h2_request/10), so an
        # explicit-:http2 request would have downgraded anyway.
        if H1OnlyCache.h1_only?(host, port) do
          Logger.debug(
            "[StreamingHttpAdapter] #{host}:#{port} cached as H1-only — " <>
              "skipping H2 handshake, using HTTP/1.1 outbound"
          )

          h1_request(tenant_id, scheme, host, port, path, method, headers, body, opts, timeout)
        else
          h2_request(tenant_id, scheme, host, port, path, method, headers, body, opts, timeout)
        end

      true ->
        {:error, {:unknown_protocol_preference, proto_pref}}
    end
  end

  # When `:protocol_preference` is not in opts (the common case at the
  # legacy call sites that build opts via build_upstream_request_opts/2),
  # source it from tenant settings — same precedence rule as
  # HttpClientAdapter.request/5 lines 30-41.
  defp resolve_protocol_preference(opts, tenant_id) do
    case Keyword.fetch(opts, :protocol_preference) do
      {:ok, pref} ->
        pref

      :error ->
        settings = Settings.get_settings(tenant_id)
        Map.get(settings, :outbound_protocol_preference, :http1)
    end
  end

  @doc """
  Issue an async upstream HTTP/2 request. Mirrors
  `HttpClientAdapter.request_async/5`.

  Returns:
    * `{:ok, caller_ref, :http2}` — request started, drainer process
      will forward response events through `opts[:response_callback]`
      and send `{:http2_completion, caller_ref, result}` to the
      calling process on completion (success or failure).
    * `{:fallback_to_sync, reason}` — async path not available for
      this request shape (HTTP/1.1 outbound, missing callback, etc.).
      Caller should retry via `request/5`.
    * `{:error, term}` — request couldn't be started at all.

  The response_callback is invoked with `{:status, code}`,
  `{:headers, list}`, `{:data, chunk}`, `{:trailers, list}` messages
  in that order; the callback closes over the caller's
  `streaming_request_id` so the messages it emits arrive correctly
  tagged on the calling process.

  ## Options

    * `:tenant_id` — registry key for holder selection (default
      `"default"`).
    * `:timeout` — per-request deadline in ms (default 60_000). On
      timeout the drainer resets the stream and emits an error
      completion.
    * `:protocol_preference` — must be `:http2`. Any other value
      returns `{:fallback_to_sync, :not_http2}`.
    * `:response_callback` — required for the async path; without it
      `{:fallback_to_sync, :no_callback}` is returned.
  """
  @spec request_async(method(), String.t(), headers_in(), iodata() | nil, keyword()) ::
          {:ok, reference(), :http2} | {:fallback_to_sync, atom()} | {:error, term()}
  def request_async(method, url, headers, body, opts \\ []) do
    uri = URI.parse(url)
    scheme = parse_scheme(uri.scheme)
    host = uri.host
    port = uri.port || default_port(scheme)
    path = build_path(uri)
    tenant_id = Keyword.get(opts, :tenant_id, "default")
    timeout = Keyword.get(opts, :timeout, @default_timeout_ms)
    proto_pref = resolve_protocol_preference(opts, tenant_id)
    response_callback = Keyword.get(opts, :response_callback)

    cond do
      is_nil(host) ->
        {:error, :invalid_url}

      proto_pref not in [:http2, :auto] ->
        {:fallback_to_sync, :not_http2}

      not is_function(response_callback, 1) ->
        {:fallback_to_sync, :no_callback}

      H1OnlyCache.h1_only?(host, port) ->
        # Upstream recently failed the H2 handshake (ALPN mismatch /
        # h2c). Skip the doomed handshake here — the sync path's own
        # cache check routes the retry straight to the H1 pool.
        {:fallback_to_sync, :h1_only_cached}

      true ->
        spawn_h2_async_drainer(
          tenant_id,
          scheme,
          host,
          port,
          path,
          method,
          headers,
          body,
          response_callback,
          opts,
          timeout
        )
    end
  end

  defp spawn_h2_async_drainer(
         tenant_id,
         scheme,
         host,
         port,
         path,
         method,
         headers,
         body,
         response_callback,
         opts,
         timeout
       ) do
    decoded_headers = build_h2_request_headers(method, scheme, host, port, path, headers)
    has_body? = body_present?(body)

    acquire_opts =
      opts
      |> Keyword.take([:connect_timeout_ms, :tls_opts, :idle_close_ms])

    # Acquire happens synchronously here (not in the spawned drainer)
    # so an ALPN-mismatch upstream surfaces as `{:fallback_to_sync,
    # :alpn_no_match}` BEFORE we hand a caller_ref back. The caller
    # (http_proxy_server.ex:7908) routes that to the sync path,
    # which then performs the H1 fallback via h2_request/10 →
    # h1_request/10.
    case H2ConnectionHolder.acquire(tenant_id, host, port, scheme, acquire_opts) do
      {:ok, holder} ->
        spawn_h2_async_drainer_on_holder(
          holder,
          decoded_headers,
          has_body?,
          body,
          response_callback,
          timeout
        )

      {:error, reason} ->
        cond do
          h2_alpn_failure?(reason) ->
            H1OnlyCache.mark_h1_only(host, port)
            {:fallback_to_sync, :alpn_no_match}

          scheme == :http and h2c_handshake_failure?(reason) ->
            # Cleartext upstream rejected the H2 preface/SETTINGS
            # exchange — same downgrade as the ALPN case; the sync
            # re-entry hits the H1-only cache and goes straight to H1.
            H1OnlyCache.mark_h1_only(host, port)
            {:fallback_to_sync, :h2c_handshake_failed}

          true ->
            {:error, reason}
        end
    end
  end

  defp spawn_h2_async_drainer_on_holder(
         holder,
         decoded_headers,
         has_body?,
         body,
         response_callback,
         timeout
       ) do
    caller_pid = self()
    caller_ref = make_ref()

    spawn(fn ->
      # Wrap the drain in try/rescue/catch so a RAISE or EXIT inside
      # `open_stream`/`maybe_send_h2_body`/`drain_h2_response_async` (e.g. the
      # holder process is gone and `open_stream` raises instead of returning
      # `{:error, _}`) is still turned into a `{:http2_completion, ...}` message.
      # Without this the bare `spawn` could die before sending, leaving the
      # caller's `do_realtime_streaming_loop` blocked until its read-timeout
      # `after` clause fires (fail-slow). Converting the crash to an `{:error,
      # {:drainer_crashed, _}}` result makes it fail-fast and is recorded like
      # any other upstream error. (An untrappable `:kill` is not a concern here
      # — nothing force-kills this drainer; the caller's timeout remains the
      # final backstop.)
      result =
        try do
          with {:ok, stream_handle} <-
                 H2ConnectionHolder.open_stream(holder, decoded_headers, not has_body?),
               :ok <- maybe_send_h2_body(stream_handle, body) do
            drain_h2_response_async(stream_handle, response_callback, timeout)
          else
            {:error, reason} = error ->
              # Log before returning — `open_stream`/`maybe_send_h2_body` failed
              # (e.g. holder gone, flow-control/send error). Project rule: every
              # error is logged; this one was previously invisible in error.log.
              Logger.warning(
                "[StreamingHttpAdapter] H2 drainer failed before response: #{inspect(reason)}"
              )

              error
          end
        rescue
          e -> {:error, {:drainer_crashed, Exception.message(e)}}
        catch
          kind, reason -> {:error, {:drainer_crashed, {kind, reason}}}
        end

      send(caller_pid, {:http2_completion, caller_ref, result})
    end)

    {:ok, caller_ref, :http2}
  end

  # Same lifecycle as `drain_h2_response/2`, but emits events through
  # the response_callback (so the real-time forwarder sees them as
  # they arrive) AND assembles a final `%Response{}` to return via
  # `{:http2_completion, caller_ref, _}` for recording / fallback.
  defp drain_h2_response_async(%{ref: ref} = handle, callback, timeout) do
    deadline = System.monotonic_time(:millisecond) + timeout

    drain_h2_async_loop(
      ref,
      handle,
      callback,
      _phase = :head,
      _status = nil,
      _hdrs = [],
      _body = [],
      _trailers = nil,
      deadline
    )
  end

  defp drain_h2_async_loop(
         ref,
         handle,
         callback,
         phase,
         status,
         hdrs,
         body_acc,
         trailers,
         deadline
       ) do
    remaining = max(0, deadline - System.monotonic_time(:millisecond))

    receive do
      {:h2_stream, ^ref, {:headers, decoded, end_stream?}} ->
        case phase do
          :head ->
            {new_status, regular} = split_pseudo_headers(decoded)
            safe_callback(callback, {:status, new_status})
            safe_callback(callback, {:headers, regular})

            if end_stream? do
              {:ok, build_h2_response_struct(new_status, regular, body_acc, trailers)}
            else
              drain_h2_async_loop(
                ref,
                handle,
                callback,
                :body,
                new_status,
                regular,
                body_acc,
                trailers,
                deadline
              )
            end

          :body ->
            new_trailers =
              decoded
              |> Enum.reject(fn {k, _} -> String.starts_with?(k, ":") end)
              |> Enum.map(fn {k, v} -> {String.downcase(k), v} end)

            safe_callback(callback, {:trailers, new_trailers})

            {:ok, build_h2_response_struct(status, hdrs, body_acc, new_trailers)}
        end

      {:h2_stream, ^ref, {:data, bytes, end_stream?}} ->
        # Receive-side backpressure ack: this loop consumes DATA as fast as
        # it arrives (callback delivery), so confirm consumption right
        # away — the holder only credits the upstream over acked bytes.
        H2ConnectionHolder.ack_recv(handle, byte_size(bytes))
        safe_callback(callback, {:data, bytes})

        # Deliberately NOT accumulated into body_acc: the async path
        # requires a response_callback (request_async/5 falls back to
        # sync without one), and the realtime streaming loop in
        # http_proxy_server already feeds every {:data, _} chunk into
        # the StreamingBodyCollector (handle_streaming_data_chunk).
        # finalize_realtime_streaming then re-adds response.body to that
        # SAME collector (add_body_to_collector_if_present), so a
        # buffered copy here would both hold the full body in memory for
        # nothing and double-add the recorded response body. Keeping
        # response.body empty matches the sync-path zeroing (240c681d).
        if end_stream? do
          {:ok, build_h2_response_struct(status, hdrs, body_acc, trailers)}
        else
          drain_h2_async_loop(
            ref,
            handle,
            callback,
            phase,
            status,
            hdrs,
            body_acc,
            trailers,
            deadline
          )
        end

      {:h2_stream, ^ref, {:rst_stream, code}} ->
        {:error, {:upstream_rst, code}}

      {:h2_stream, ^ref, evt} when evt in [:flow_paused, :flow_resumed] ->
        drain_h2_async_loop(
          ref,
          handle,
          callback,
          phase,
          status,
          hdrs,
          body_acc,
          trailers,
          deadline
        )

      {:h2_holder, _pid, {:closed, reason}} ->
        {:error, {:upstream_closed, reason}}

      {:h2_holder, _pid, {:goaway, _last_id, code}} ->
        {:error, {:upstream_goaway, code}}

      {:h2_holder, _pid, {:settings_changed, _}} ->
        drain_h2_async_loop(
          ref,
          handle,
          callback,
          phase,
          status,
          hdrs,
          body_acc,
          trailers,
          deadline
        )

      other ->
        # Drain any unmatched message (a stale `{:h2_stream, _}` for a different
        # ref, a late monitor `:DOWN`, a racing broadcast) so it can't pile up
        # in the mailbox. The `deadline` is absolute and `remaining` is
        # recomputed from it on re-entry, so this can't extend the timeout.
        Logger.debug("[drain_h2_async_loop] discarding unexpected message: #{inspect(other)}")

        drain_h2_async_loop(
          ref,
          handle,
          callback,
          phase,
          status,
          hdrs,
          body_acc,
          trailers,
          deadline
        )
    after
      remaining ->
        H2ConnectionHolder.reset_stream(handle, 0x8)
        {:error, :timeout}
    end
  end

  # Callbacks are caller-supplied; isolate the drainer from raises so
  # one bad callback doesn't tear down the stream / leak the holder slot.
  defp safe_callback(callback, message) do
    try do
      callback.(message)
    rescue
      e ->
        Logger.warning(
          "[StreamingHttpAdapter] response_callback raised on #{inspect(elem(message, 0))}: " <>
            Exception.format(:error, e, __STACKTRACE__)
        )

        :error
    end
  end

  ## ── HTTP/1.1 outbound ────────────────────────────────────────────────

  defp h1_request(tenant_id, scheme, host, port, path, method, headers, body, opts, timeout) do
    pool_opts =
      opts
      |> Keyword.take([:connect_timeout_ms, :tls_opts, :size])

    case H1ConnectionPool.acquire(tenant_id, host, port, scheme, pool_opts) do
      {:ok, pool_pid} ->
        run_h1_transaction(pool_pid, host, port, path, method, headers, body, opts, timeout)

      {:error, reason} = error ->
        Logger.warning(
          "[StreamingHttpAdapter] H1ConnectionPool.acquire failed for " <>
            "#{host}:#{port} tenant=#{inspect(tenant_id)}: #{inspect(reason)}"
        )

        error
    end
  end

  defp run_h1_transaction(pool_pid, host, port, path, method, headers_in, body, opts, timeout) do
    method_str = method |> to_string() |> String.upcase()
    request_line = [method_str, " ", path, " HTTP/1.1\r\n"]
    header_block = build_h1_header_block(headers_in, host, port, body)
    callback = Keyword.get(opts, :response_callback)

    H1ConnectionPool.transaction(
      pool_pid,
      fn %H1Connection{} = conn ->
        # A pooled keep-alive conn may have been silently closed by the
        # peer between transactions (common when the upstream sends a
        # response and immediately closes). Detect that here and signal
        # the pool to retry with a fresh worker. This is only safe
        # BEFORE any response data has been emitted to the inbound
        # callback — once that happens we have to commit to the response
        # the caller is already seeing.
        with {:ok, conn} <- H1Connection.send_request_head(conn, request_line, header_block),
             {:ok, conn} <- maybe_send_h1_body(conn, body),
             {:ok, conn} <- H1Connection.send_body_eof(conn, nil),
             {:ok, status, resp_headers, _raw, conn} <-
               H1Connection.recv_response_head(conn, timeout) do
          chunked? = chunked_response?(resp_headers)

          # Emit status + headers BEFORE body bytes arrive so the
          # legacy proxy plumbing can write response headers to the
          # client immediately (low TTFB). For content-length
          # responses, body chunks then stream live via the tee
          # closure inside recv_h1_body_to_buffer; for chunked
          # responses framing has to be stripped, so we still
          # buffer + emit-once at end.
          emit_status(callback, status)
          emit_headers(callback, resp_headers)

          stream_callback = if chunked?, do: nil, else: callback

          case recv_h1_body_to_buffer(conn, timeout, stream_callback) do
            {:ok, raw_body, conn} ->
              decoded =
                if chunked? do
                  payload = decode_chunked_payload(raw_body)
                  emit_data(callback, payload)
                  payload
                else
                  # callback already saw each chunk via the tee
                  raw_body
                end

              # When a streaming callback delivered the body to the
              # inbound writer, zero out the response.body so the
              # writer treats this as "streaming completed" (flush +
              # END_STREAM) and not "HTTP/1.1 fallback after partial
              # data" (RST_STREAM). Matches the legacy
              # mint_http1_pool.ex contract.
              response_body = if is_function(callback, 1), do: "", else: decoded
              response = build_response(status, resp_headers, response_body)

              # `recv_h1_body_to_buffer` only returns `{:ok, ...}` once the body
              # is fully consumed, which marks the conn `drained?: true`; so
              # here `confirm_drain/1` provably returns `:ok | :discard` (the
              # compiler's type checker confirms the `{:error, :not_drained}`
              # clause is unreachable at this call site).
              case H1Connection.confirm_drain(conn) do
                :ok -> {:ok, response, conn}
                :discard -> {:close, response}
              end

            {:error, reason, _conn} ->
              {:error, reason}
          end
        else
          {:error, reason, _conn} when reason in [:closed, :tls_closed, :enotconn, :econnreset] ->
            {:retry, reason}

          {:error, reason} when reason in [:closed, :tls_closed, :enotconn, :econnreset] ->
            {:retry, reason}

          {:error, reason, _conn} ->
            {:error, reason}

          {:error, reason} ->
            {:error, reason}
        end
      end,
      timeout
    )
  end

  defp chunked_response?(headers_list) do
    Enum.any?(headers_list, fn {name, value} ->
      String.downcase(name) == "transfer-encoding" and
        String.downcase(value) |> String.contains?("chunked")
    end)
  end

  # Strip chunked framing from already-validated chunk-encoded bytes.
  # `H1Connection.recv_body_to/3` only returns success when the
  # H1ChunkedDecoder has seen a well-formed terminator, so we can be
  # less defensive than a full validating parser. Trailers (between
  # the 0-chunk and the final CRLF) are dropped.
  defp decode_chunked_payload(raw), do: do_decode_chunked(raw, [])

  defp do_decode_chunked(<<>>, acc), do: IO.iodata_to_binary(Enum.reverse(acc))

  defp do_decode_chunked(bytes, acc) do
    case :binary.match(bytes, "\r\n") do
      :nomatch ->
        # Validated bytes always end at the terminator — any leftover
        # without a CRLF is the post-terminator slop; ignore.
        IO.iodata_to_binary(Enum.reverse(acc))

      {pos, 2} ->
        size_line = binary_part(bytes, 0, pos)
        rest = binary_part(bytes, pos + 2, byte_size(bytes) - pos - 2)

        case parse_chunk_size(size_line) do
          0 ->
            # Final chunk; trailers + CRLF follow — stop accumulating.
            IO.iodata_to_binary(Enum.reverse(acc))

          n ->
            payload = binary_part(rest, 0, n)
            after_payload = binary_part(rest, n, byte_size(rest) - n)
            # Skip the chunk-data trailing CRLF.
            after_crlf =
              case after_payload do
                <<"\r\n", tail::binary>> -> tail
                _ -> after_payload
              end

            do_decode_chunked(after_crlf, [payload | acc])
        end
    end
  end

  defp parse_chunk_size(line) do
    # Strip optional chunk extension (";...").
    hex = line |> :binary.split(";") |> hd() |> String.trim()

    case Integer.parse(hex, 16) do
      {n, _} when n >= 0 -> n
      _ -> 0
    end
  end

  # H1Connection.recv_body_to/4 folds body bytes through a 2-arity sink.
  # Two modes:
  #   * no callback (buffered, or chunked-with-callback where framing
  #     must be stripped before emit) — accumulate iodata so the caller
  #     can decode / return the full body;
  #   * streaming callback — the callback is the SOLE consumer: each
  #     chunk is emitted as it arrives so the client sees bytes flowing,
  #     and run_h1_transaction discards the buffered body anyway
  #     (`response_body = if is_function(callback, 1), do: ""`). Don't
  #     accumulate a second, never-read copy of the full body in memory.
  defp recv_h1_body_to_buffer(conn, timeout, stream_callback) do
    sink =
      if is_function(stream_callback, 1) do
        fn bytes, buf ->
          safe_callback(stream_callback, {:data, bytes})
          {:ok, buf}
        end
      else
        fn bytes, buf -> {:ok, [buf | bytes]} end
      end

    case H1Connection.recv_body_to(conn, sink, [], timeout_ms: timeout) do
      {:ok, _bytes, captured, new_conn} -> {:ok, IO.iodata_to_binary(captured), new_conn}
      {:error, reason, _captured, new_conn} -> {:error, reason, new_conn}
    end
  end

  defp maybe_send_h1_body(conn, nil), do: {:ok, conn}
  defp maybe_send_h1_body(conn, ""), do: {:ok, conn}

  defp maybe_send_h1_body(conn, body) when is_binary(body) or is_list(body) do
    H1Connection.send_body_chunk(conn, body)
  end

  ## ── request header serialisation ─────────────────────────────────────

  defp build_h1_header_block(headers_in, host, port, body) do
    list = normalize_headers(headers_in)

    {has_host?, has_cl?, has_te?} =
      Enum.reduce(list, {false, false, false}, fn {name, _v}, {h, c, t} ->
        down = String.downcase(name)
        {h or down == "host", c or down == "content-length", t or down == "transfer-encoding"}
      end)

    lines =
      list
      |> Enum.map(fn {name, value} -> [name, ": ", value, "\r\n"] end)

    host_line =
      if has_host? do
        []
      else
        [["Host: ", host_port_str(host, port), "\r\n"]]
      end

    cl_line =
      cond do
        has_cl? or has_te? ->
          []

        is_binary(body) and byte_size(body) > 0 ->
          [["Content-Length: ", Integer.to_string(byte_size(body)), "\r\n"]]

        # `body` may be iodata (a list); `maybe_send_h1_body/2` forwards lists
        # verbatim, so without a length header the request would have a body
        # with no framing — many H1 servers reject or hang on that.
        is_list(body) and body != [] ->
          [["Content-Length: ", Integer.to_string(IO.iodata_length(body)), "\r\n"]]

        true ->
          []
      end

    IO.iodata_to_binary([host_line, cl_line, lines, "\r\n"])
  end

  # Accept both shapes: [{name, value}, ...] and %{name => value | [value]}.
  # Multi-value map entries flatten to repeated header lines.
  defp normalize_headers(headers) when is_list(headers) do
    Enum.flat_map(headers, fn
      {name, values} when is_list(values) ->
        Enum.map(values, fn v -> {to_string(name), to_string(v)} end)

      {name, value} ->
        [{to_string(name), to_string(value)}]
    end)
  end

  defp normalize_headers(headers) when is_map(headers) do
    Enum.flat_map(headers, fn
      {name, values} when is_list(values) ->
        Enum.map(values, fn v -> {to_string(name), to_string(v)} end)

      {name, value} ->
        [{to_string(name), to_string(value)}]
    end)
  end

  defp host_port_str(host, 80), do: host
  defp host_port_str(host, 443), do: host
  defp host_port_str(host, port), do: "#{host}:#{port}"

  ## ── response struct assembly ─────────────────────────────────────────

  defp build_response(status, headers_list, body_bin) do
    %Response{
      status: status,
      headers: combine_response_headers(headers_list),
      body: body_bin,
      trailers: nil,
      private: %{
        protocol_version: "HTTP/1.1",
        protocol_negotiated: true,
        alpn_protocol: nil
      }
    }
  end

  # H1Connection.parse_headers/1 already lowercases header names and
  # produces a [{lc_name, value}, ...] list. Combine duplicates into a
  # value list per the Response type contract (%{name => [values]}).
  defp combine_response_headers(headers_list) do
    Enum.reduce(headers_list, %{}, fn {name, value}, acc ->
      Map.update(acc, name, [value], fn existing -> existing ++ [value] end)
    end)
  end

  ## ── HTTP/2 outbound ──────────────────────────────────────────────────

  defp h2_request(tenant_id, scheme, host, port, path, method, headers, body, opts, timeout) do
    acquire_opts =
      opts
      |> Keyword.take([:connect_timeout_ms, :tls_opts, :idle_close_ms])

    case H2ConnectionHolder.acquire(tenant_id, host, port, scheme, acquire_opts) do
      {:ok, holder} ->
        do_h2_request_on_holder(
          holder,
          scheme,
          host,
          port,
          path,
          method,
          headers,
          body,
          opts,
          timeout
        )

      {:error, reason} ->
        if h2_fallback_eligible?(scheme, reason) do
          # Upstream doesn't speak h2 — either ALPN didn't negotiate it
          # (TLS) or the h2c preface/SETTINGS exchange failed
          # (cleartext). Both surface from acquire BEFORE any request
          # bytes are sent, so transparently downgrading to HTTP/1.1
          # outbound is replay-safe — matching MintPoolHttpClient's
          # `{:http1_fallback_final, _}` contract that the legacy sync
          # call sites (http_proxy_server.ex:7929+) already handle.
          # Remember the negative result so subsequent requests skip
          # the doomed H2 handshake until the cache entry expires.
          Logger.info(
            "[StreamingHttpAdapter] H2 unavailable for #{host}:#{port} " <>
              "(#{inspect(reason)}); falling back to HTTP/1.1 outbound"
          )

          H1OnlyCache.mark_h1_only(host, port)

          h1_result =
            h1_request(tenant_id, scheme, host, port, path, method, headers, body, opts, timeout)

          {:http1_fallback_final, h1_result}
        else
          {:error, reason}
        end
    end
  end

  # H1 fallback is only safe for CONNECT/handshake-phase failures —
  # nothing has been sent on a stream yet, so no replay/idempotency
  # concern. Post-handshake request failures must surface as errors.
  # Both predicates below match acquire-phase shapes exclusively.
  defp h2_fallback_eligible?(scheme, reason) do
    h2_alpn_failure?(reason) or (scheme == :http and h2c_handshake_failure?(reason))
  end

  defp do_h2_request_on_holder(
         holder,
         scheme,
         host,
         port,
         path,
         method,
         headers,
         body,
         opts,
         timeout
       ) do
    decoded_headers = build_h2_request_headers(method, scheme, host, port, path, headers)
    has_body? = body_present?(body)
    callback = Keyword.get(opts, :response_callback)

    case H2ConnectionHolder.open_stream(holder, decoded_headers, not has_body?) do
      {:ok, stream_handle} ->
        case maybe_send_h2_body(stream_handle, body) do
          :ok ->
            drain_h2_response(stream_handle, timeout, callback)

          {:error, reason} ->
            H2ConnectionHolder.reset_stream(stream_handle, 0x8)
            {:error, reason}
        end

      {:error, _} = error ->
        error
    end
  end

  @doc false
  # Matches the TLS-ALPN failure shape that H2ConnectionHolder.acquire/5
  # surfaces when the upstream doesn't advertise h2 in its ServerHello.
  # Two wire shapes exist:
  #   * `{:tls_alert, {:no_application_protocol, _}}` — raw `:ssl.connect`
  #     error, surfaced by `H2Connector.open/4`.
  #   * `{:tls_connect_failed, {:tls_alert, {:no_application_protocol, _}}}`
  #     — wrapped shape used by `H1Connection.connect_tls/5`. Included
  #     here for symmetry / future-proofing if the wrapping ever
  #     migrates to H2Connector too.
  #   * `{:alpn_no_h2, _}` and `{:alpn_negotiated_other, _}` — explicit
  #     post-handshake checks the H2Connector does when an ALPN
  #     extension WAS negotiated but didn't pick `h2`.
  # Public so the test suite can verify the predicate without a real
  # TLS upstream.
  def h2_alpn_failure?({:tls_alert, {:no_application_protocol, _}}), do: true

  def h2_alpn_failure?({:tls_connect_failed, {:tls_alert, {:no_application_protocol, _}}}),
    do: true

  def h2_alpn_failure?(:alpn_no_h2), do: true
  def h2_alpn_failure?({:alpn_negotiated_other, _}), do: true

  def h2_alpn_failure?(_), do: false

  @doc false
  # h2c (cleartext prior-knowledge) handshake failure shapes.
  # `H2Connector.open/4` on an `http://` target has no ALPN gate
  # (`verify_alpn_h2(_, :http)` is a no-op) — it sends the H2 preface +
  # SETTINGS and then reads until the peer's SETTINGS frame arrives. An
  # HTTP/1.1-only upstream at that point either:
  #   * answers with HTTP/1.1 bytes, which the H2FrameRouter rejects —
  #     `:frame_size_error` (a status line parses as an oversized
  #     frame) or one of the CONTINUATION/header-block shapes,
  #   * closes the socket — `:closed` / `:econnreset` / `:enotconn` /
  #     `:epipe` from the `gen_tcp` send/recv, or
  #   * keeps waiting for a complete HTTP/1.1 request — `:timeout` on
  #     the SETTINGS read.
  # All of these surface from `H2ConnectionHolder.acquire/5` BEFORE any
  # request bytes are sent on a stream, so an H1 retry is replay-safe.
  # CRITICAL boundary: this predicate must only ever be applied to
  # acquire/5 errors (h2_fallback_eligible?/2 call sites do exactly
  # that) — post-handshake request failures (`{:upstream_rst, _}`,
  # `{:upstream_goaway, _}`, `{:upstream_closed, _}`, and drain-loop
  # `:timeout`s, which share the `:timeout` atom matched here) must
  # surface as errors, never silently retry on H1. Public so the test
  # suite can verify the predicate without a real upstream.
  def h2c_handshake_failure?(reason)
      when reason in [
             :frame_size_error,
             :unexpected_continuation,
             :header_block_too_large,
             :continuation_interleaved,
             :timeout,
             :closed,
             :econnreset,
             :enotconn,
             :epipe
           ],
      do: true

  def h2c_handshake_failure?(_), do: false

  defp body_present?(nil), do: false
  defp body_present?(""), do: false
  defp body_present?(body) when is_binary(body), do: byte_size(body) > 0
  defp body_present?(body) when is_list(body), do: IO.iodata_length(body) > 0

  defp maybe_send_h2_body(_handle, nil), do: :ok
  defp maybe_send_h2_body(_handle, ""), do: :ok

  defp maybe_send_h2_body(handle, body) do
    H2ConnectionHolder.send_data(handle, body, true)
  end

  defp build_h2_request_headers(method, scheme, host, port, path, headers_in) do
    method_str = method |> to_string() |> String.upcase()
    authority = h2_authority(host, port, scheme)

    pseudo = [
      {":method", method_str},
      {":scheme", to_string(scheme)},
      {":authority", authority},
      {":path", path}
    ]

    regular =
      headers_in
      |> normalize_headers()
      |> Enum.reject(fn {name, _value} ->
        String.downcase(name) in [
          "host",
          "connection",
          "keep-alive",
          "proxy-connection",
          "transfer-encoding",
          "upgrade"
        ]
      end)
      |> Enum.map(fn {name, value} -> {String.downcase(name), to_string(value)} end)

    pseudo ++ regular
  end

  defp h2_authority(host, port, :https) when port == 443, do: host
  defp h2_authority(host, port, :http) when port == 80, do: host
  defp h2_authority(host, port, _), do: "#{host}:#{port}"

  # Drain loop: collects `{:h2_stream, ref, _}` events for `stream_handle.ref`
  # into a `%Response{}` AND emits each event live through `callback`
  # (if any). Live emission matters: legacy proxy plumbing (e.g.
  # http_proxy_server's realtime streaming loop, H2StreamWriter) relies
  # on chunks flowing to the client as they arrive — buffering the
  # whole body before emitting one giant `{:data, body}` blocks the
  # downstream until the upstream finishes, which causes large-response
  # timeouts on the H2→H2 passthrough path.
  #
  # First HEADERS event → emits {:status, _} and {:headers, _} via
  # callback. Each DATA event → emits {:data, chunk}. Second HEADERS
  # after data is treated as trailers per RFC 7540 §8.1 and emits
  # {:trailers, _}.
  defp drain_h2_response(%{ref: ref} = handle, timeout, callback) do
    deadline = System.monotonic_time(:millisecond) + timeout

    drain_h2_loop(
      ref,
      handle,
      callback,
      _phase = :head,
      _status = nil,
      _hdrs = [],
      _body = [],
      _trailers = nil,
      deadline
    )
  end

  defp drain_h2_loop(ref, handle, callback, phase, status, hdrs, body_acc, trailers, deadline) do
    remaining = max(0, deadline - System.monotonic_time(:millisecond))

    receive do
      {:h2_stream, ^ref, {:headers, decoded, end_stream?}} ->
        case phase do
          :head ->
            {new_status, regular} = split_pseudo_headers(decoded)
            emit_status(callback, new_status)
            emit_headers(callback, regular)

            if end_stream? do
              {:ok,
               build_h2_response_struct(
                 new_status,
                 regular,
                 response_body_acc(body_acc, callback),
                 trailers
               )}
            else
              drain_h2_loop(
                ref,
                handle,
                callback,
                :body,
                new_status,
                regular,
                body_acc,
                trailers,
                deadline
              )
            end

          :body ->
            new_trailers =
              decoded
              |> Enum.reject(fn {k, _} -> String.starts_with?(k, ":") end)
              |> Enum.map(fn {k, v} -> {String.downcase(k), v} end)

            emit_trailers(callback, new_trailers)

            {:ok,
             build_h2_response_struct(
               status,
               hdrs,
               response_body_acc(body_acc, callback),
               new_trailers
             )}
        end

      {:h2_stream, ^ref, {:data, bytes, end_stream?}} ->
        # Receive-side backpressure ack: consumed immediately (emit +
        # accumulate) — the holder only credits the upstream over acked bytes.
        H2ConnectionHolder.ack_recv(handle, byte_size(bytes))
        emit_data(callback, bytes)

        # Only buffer when there is no streaming callback: with one, the
        # body already rode to the inbound writer via emit_data and
        # response_body_acc/2 zeroes response.body at build time anyway —
        # accumulating would hold a redundant full copy in memory.
        new_body = if is_function(callback, 1), do: body_acc, else: [body_acc, bytes]

        if end_stream? do
          {:ok,
           build_h2_response_struct(status, hdrs, response_body_acc(new_body, callback), trailers)}
        else
          drain_h2_loop(ref, handle, callback, phase, status, hdrs, new_body, trailers, deadline)
        end

      {:h2_stream, ^ref, {:rst_stream, code}} ->
        {:error, {:upstream_rst, code}}

      {:h2_stream, ^ref, evt} when evt in [:flow_paused, :flow_resumed] ->
        drain_h2_loop(ref, handle, callback, phase, status, hdrs, body_acc, trailers, deadline)

      {:h2_holder, _pid, {:closed, reason}} ->
        {:error, {:upstream_closed, reason}}

      {:h2_holder, _pid, {:goaway, _last_id, code}} ->
        {:error, {:upstream_goaway, code}}

      {:h2_holder, _pid, {:settings_changed, _}} ->
        drain_h2_loop(ref, handle, callback, phase, status, hdrs, body_acc, trailers, deadline)

      other ->
        # Drain unmatched messages so they can't accumulate in the mailbox.
        # `deadline` is absolute (remaining is recomputed on re-entry), so this
        # cannot extend the timeout.
        Logger.debug("[drain_h2_loop] discarding unexpected message: #{inspect(other)}")
        drain_h2_loop(ref, handle, callback, phase, status, hdrs, body_acc, trailers, deadline)
    after
      remaining ->
        H2ConnectionHolder.reset_stream(handle, 0x8)
        {:error, :timeout}
    end
  end

  # When a streaming callback handled the body, zero the response.body
  # so downstream writers (h2_stream_writer) treat the response as
  # "streaming completed" and emit END_STREAM, not as an
  # "HTTP/1.1 fallback after partial data" (which sends RST_STREAM).
  # Matches the legacy mint_http1_pool.ex contract.
  defp response_body_acc(body_acc, callback) do
    if is_function(callback, 1), do: [], else: body_acc
  end

  defp emit_status(callback, status) when is_function(callback, 1),
    do: safe_callback(callback, {:status, status})

  defp emit_status(_, _), do: :ok

  defp emit_headers(callback, headers_list) when is_function(callback, 1),
    do: safe_callback(callback, {:headers, headers_list})

  defp emit_headers(_, _), do: :ok

  defp emit_data(callback, bytes) when is_function(callback, 1) and byte_size(bytes) > 0,
    do: safe_callback(callback, {:data, bytes})

  defp emit_data(_, _), do: :ok

  defp emit_trailers(callback, trailers)
       when is_function(callback, 1) and trailers != [] and trailers != nil,
       do: safe_callback(callback, {:trailers, trailers})

  defp emit_trailers(_, _), do: :ok

  defp split_pseudo_headers(decoded) do
    {pseudo, regular} = Enum.split_with(decoded, fn {k, _} -> String.starts_with?(k, ":") end)

    status =
      case Enum.find(pseudo, fn {k, _} -> k == ":status" end) do
        {":status", v} when is_binary(v) -> parse_status(v)
        _ -> nil
      end

    regular_lc = Enum.map(regular, fn {k, v} -> {String.downcase(k), v} end)
    {status, regular_lc}
  end

  defp parse_status(s) do
    case Integer.parse(s) do
      {n, _} -> n
      _ -> nil
    end
  end

  defp build_h2_response_struct(status, headers_list, body_iolist, trailers) do
    %Response{
      status: status,
      headers: combine_response_headers(headers_list),
      body: IO.iodata_to_binary(body_iolist),
      trailers: trailers,
      private: %{
        protocol_version: "HTTP/2",
        protocol_negotiated: true,
        alpn_protocol: "h2"
      }
    }
  end

  ## ── url helpers ──────────────────────────────────────────────────────

  defp build_path(%URI{path: nil} = uri), do: append_query("/", uri.query)
  defp build_path(%URI{path: p} = uri), do: append_query(p, uri.query)

  defp append_query(path, nil), do: path
  defp append_query(path, ""), do: path
  defp append_query(path, query), do: path <> "?" <> query

  defp parse_scheme("https"), do: :https
  defp parse_scheme(_), do: :http

  defp default_port(:https), do: 443
  defp default_port(:http), do: 80
end
