defmodule ReactiveProxy.Proxy.ByteFaithfulForward do
  @moduledoc """
  Top-level handler for the byte-faithful HTTP/1.1 forwarding path.

  Owns the inbound socket for its lifetime. Lazily opens an upstream socket on
  the first request and keeps it open for subsequent requests on the same
  inbound connection (1:1 inbound-to-upstream mapping; no pooling).

  See `specs/021-implement-a-byte/contracts/internal-modules.md` §
  ByteFaithfulForward and `specs/021-implement-a-byte/spec.md` for the full
  contract.

  Per-request flow:
    1. Parse request via `Http1RequestParser` (preserves raw bytes)
    2. Apply rules via `RoutingRuleEngine.apply_with_decision/2`
    3. Dispatch:
         * `:unchanged` → forward raw bytes via `Http1BodyTee`, copy response
         * `:transformed` → hand off to parse-reserialize handler (TODO)
         * `:mock` → write mock response to inbound; do not touch upstream

  Recording: after the relay completes, the captured request body, response
  status, response headers map, and response body buffer (each bounded at
  1 MB) are passed to `HttpExchangeRecorder.record_exchange_async/3` with
  `forwarding_mode: :byte_faithful`. Capture is purely additive — the
  inbound and upstream sockets see verbatim client bytes regardless of
  recording outcome.
  """

  require Logger
  alias ReactiveProxy.Proxy.Http1BodyTee
  alias ReactiveProxy.Proxy.Http1RequestParser
  alias ReactiveProxy.Proxy.HttpExchangeRecorder
  alias ReactiveProxy.Proxy.RoutingRuleEngine

  @recv_timeout 30_000
  @keep_alive_idle_timeout 5_000
  @upstream_connect_timeout 10_000
  @max_request_bytes 1_048_576
  @capture_max_bytes 1_048_576

  @type socket :: :gen_tcp.socket() | :ssl.sslsocket() | {:mock, pid}
  @type transport :: :tcp | :tls | :mock
  @type reason :: term

  @spec handle_connection(socket, String.t(), Ecto.UUID.t() | nil, map, keyword) ::
          :ok | {:error, reason}
  def handle_connection(inbound_socket, client_ip, tenant_id, auth_info, opts) do
    state = %{
      inbound: inbound_socket,
      upstream: nil,
      upstream_addr: nil,
      client_ip: client_ip,
      tenant_id: tenant_id,
      auth_info: auth_info,
      opts: opts,
      pipeline_buffer: Keyword.get(opts, :initial_data, <<>>)
    }

    Process.put(:byte_faithful_upstream, nil)
    Process.put(:byte_faithful_scheme, scheme_for_transport(transport(inbound_socket)))

    case Keyword.get(opts, :upstream_authority) do
      {host, port} when is_binary(host) and is_integer(port) and port > 0 ->
        Process.put(:byte_faithful_upstream_authority, {host, port})

      _ ->
        :ok
    end

    try do
      loop(state)
    rescue
      e ->
        Logger.error(
          "ByteFaithfulForward crashed: #{inspect(e)}\n" <>
            Exception.format_stacktrace(__STACKTRACE__)
        )

        {:error, {:exception, e}}
    after
      close_tracked_upstream()
      Process.delete(:byte_faithful_upstream)
      Process.delete(:byte_faithful_upstream_authority)
      Process.delete(:byte_faithful_scheme)
    end
  end

  defp scheme_for_transport(:tls), do: "https"
  defp scheme_for_transport(_), do: "http"

  defp current_scheme do
    case Process.get(:byte_faithful_scheme) do
      s when is_binary(s) -> s
      _ -> "http"
    end
  end

  defp close_tracked_upstream do
    case Process.get(:byte_faithful_upstream) do
      nil -> :ok
      socket -> do_close(socket)
    end
  end

  # --- main loop ---

  defp loop(state) do
    case read_request(state) do
      {:ok, parsed, rest, state} ->
        state = %{state | pipeline_buffer: rest}
        handle_request(parsed, state)

      {:error, reason} when reason in [:closed, :timeout, :etimedout] ->
        # Clean disconnect or idle keep-alive expiry — no error to log.
        :ok

      {:error, reason} ->
        Logger.warning("ByteFaithfulForward: read_request failed: #{inspect(reason)}")
        send_error(state.inbound, 400)
        {:error, reason}
    end
  end

  defp read_request(state) do
    # `total: 0` means we haven't observed any request bytes yet — the next
    # recv is an idle keep-alive wait, so use the short timeout. Once we've
    # received any bytes of a request, switch to the full @recv_timeout.
    read_request_loop(Http1RequestParser.new(), state.pipeline_buffer, state, 0)
  end

  defp read_request_loop(_parser, _buf, _state, total) when total > @max_request_bytes do
    {:error, :request_too_large}
  end

  defp read_request_loop(parser, buf, state, total) do
    case Http1RequestParser.feed(parser, buf) do
      {:complete, parsed, rest} ->
        {:ok, parsed, rest, state}

      {:incomplete, parser} ->
        timeout =
          if total == 0 and buf == <<>>,
            do: @keep_alive_idle_timeout,
            else: @recv_timeout

        case do_recv(state.inbound, 0, timeout) do
          {:ok, more} -> read_request_loop(parser, more, state, total + byte_size(more))
          {:error, _} = err -> err
        end

      {:error, _} = err ->
        err
    end
  end

  # --- per-request dispatch ---

  defp handle_request(parsed, state) do
    rule_request = build_rule_request(parsed, state)

    cond do
      auto_mock_request?(rule_request.headers) ->
        # `REACTIVE-PROXY-TEST-CREATE/UPDATE/DELETE` headers drive the
        # `AutoMockCreator` from inside the parse-reserialize handler; the
        # byte-faithful path has no hook for the response-side observation
        # those need. Fall back so the auto-create/update/delete logic runs.
        Logger.debug(
          "ByteFaithfulForward: auto-mock header present, falling back to parse-reserialize"
        )

        raw_bytes = parsed.raw_request_line <> parsed.raw_headers <> state.pipeline_buffer
        {:fallback, raw_bytes}

      true ->
        # Mocks live in the `Tests` resource and are dispatched independently
        # of the rule engine (FR-005). Check those first so a mock match
        # short-circuits before any rule evaluation, with no upstream
        # connection.
        case ReactiveProxy.Testing.TestExecutor.execute(rule_request, state.tenant_id) do
          {:ok, mock_response} ->
            handle_test_executor_mock(parsed, state, mock_response)

          {:spy_and_continue, _spy_info} ->
            # Spies forward to upstream and inject `reactive-proxy-test-*`
            # metadata into the response — both impossible without parsing or
            # reserializing the response. Hand off to the parse-reserialize
            # handler (same shape as a rule transformation).
            Logger.debug("ByteFaithfulForward: spy matched, falling back to parse-reserialize")

            raw_bytes = parsed.raw_request_line <> parsed.raw_headers <> state.pipeline_buffer
            {:fallback, raw_bytes}

          _ ->
            apply_rules_and_dispatch(parsed, state, rule_request)
        end
    end
  end

  defp auto_mock_request?(headers) when is_map(headers) do
    case ReactiveProxy.Testing.TestMatcher.check_test_header(headers) do
      :no_header -> false
      _ -> true
    end
  end

  defp auto_mock_request?(_), do: false

  # Serialize the prepared `Response` (with `reactive-proxy-test-*` metadata
  # headers from `TestExecutor.create_response/1`) to the inbound socket and
  # record an exchange with `forwarding_mode: :mock` so the Tests resource
  # tracks the dispatch the same way as the parse-reserialize path.
  defp handle_test_executor_mock(parsed, state, mock_response) do
    requested_at = DateTime.utc_now()
    started_us = System.monotonic_time(:microsecond)
    response = ReactiveProxy.Testing.TestExecutor.create_response(mock_response)
    _ = write_response_struct(state.inbound, response)
    response_time_us = System.monotonic_time(:microsecond) - started_us

    safe_record_test_executor_mock(
      parsed,
      state,
      mock_response,
      response,
      requested_at,
      response_time_us
    )

    if keep_alive?(parsed) do
      loop(state)
    else
      :ok
    end
  end

  defp apply_rules_and_dispatch(parsed, state, rule_request) do
    case RoutingRuleEngine.apply_with_decision(rule_request, state.tenant_id) do
      {:unchanged, _} ->
        forward_unchanged(parsed, state)

      {:transformed, _transformed} ->
        # FR-014: any rule mutation invalidates byte fidelity. Hand the inbound
        # socket back to the parse-reserialize handler with the raw request
        # bytes (head + already-buffered body bytes) re-prepended, so the
        # existing handler re-parses and forwards normally. The recorded
        # exchange picks up `forwarding_mode: :parse_reserialize` from
        # `HttpExchangeRecorder` defaults.
        Logger.debug(
          "ByteFaithfulForward: rule transformed request, falling back to parse-reserialize"
        )

        raw_bytes = parsed.raw_request_line <> parsed.raw_headers <> state.pipeline_buffer
        {:fallback, raw_bytes}

      {:mock, mock} ->
        write_mock_response(state.inbound, mock)
        # Stay on inbound for keep-alive; do not open upstream
        if keep_alive?(parsed) do
          loop(state)
        else
          :ok
        end
    end
  end

  # --- :unchanged path ---

  defp forward_unchanged(parsed, state) do
    forward_unchanged(parsed, state, _retry_allowed = true)
  end

  defp forward_unchanged(parsed, state, retry_allowed) do
    requested_at = DateTime.utc_now()
    started_us = System.monotonic_time(:microsecond)
    was_cached_upstream = state.upstream != nil

    case ensure_upstream(state, parsed) do
      {:ok, state} ->
        ensure_upstream_us = System.monotonic_time(:microsecond) - started_us

        case attempt_request(parsed, state) do
          {:ok, req_body, response, phases, state} ->
            response_time_us = System.monotonic_time(:microsecond) - started_us

            emit_request_stop(
              parsed,
              req_body,
              response,
              response_time_us,
              Map.put(phases, :ensure_upstream_us, ensure_upstream_us)
            )

            safe_record(parsed, req_body, response, %{
              state: state,
              requested_at: requested_at,
              response_time_us: response_time_us
            })

            state =
              if Map.get(response, :upstream_keep_alive?, true) do
                state
              else
                emit_upstream_close_observed(state)
                drop_upstream(state)
              end

            if keep_alive?(parsed) do
              loop(state)
            else
              :ok
            end

          {:retry_with_fresh_upstream, reason} ->
            # Stale cached upstream socket — drop it and retry once with a
            # fresh upstream. Without this, a half-closed keep-alive socket
            # forces 1 fresh outbound per inbound request → port exhaustion.
            if retry_allowed and was_cached_upstream do
              emit_upstream_event(:retry_after_stale, nil, nil, %{reason: reason})
              state = drop_upstream(state)
              forward_unchanged(parsed, state, false)
            else
              emit_request_error(parsed, :upstream_unavailable, reason, started_us)
              Logger.warning("ByteFaithfulForward: upstream connection error: #{inspect(reason)}")
              send_error(state.inbound, 502)
              {:error, reason}
            end

          {:error, reason} ->
            emit_request_error(parsed, :request_failed, reason, started_us)
            Logger.warning("ByteFaithfulForward: request error: #{inspect(reason)}")
            handle_upstream_error(parsed, state, 502, reason)
        end

      {:error, reason} ->
        emit_request_error(parsed, :upstream_connect_failed, reason, started_us)
        Logger.warning("ByteFaithfulForward: upstream connect failed: #{inspect(reason)}")
        handle_upstream_error(parsed, state, 502, reason)
    end
  end

  # Decide whether an upstream-side error should tear down the inbound
  # connection or whether we can return 502 and keep the inbound alive
  # for subsequent requests.
  #
  # We only keep inbound alive when:
  #   * the request had no body (so the inbound stream is in a clean
  #     post-headers state), and
  #   * the inbound itself is still healthy (the 502 send succeeded), and
  #   * the request asked for keep-alive
  #
  # When any of these don't hold, we return {:error, reason} so the
  # connection is torn down. Tearing inbound down on every upstream error
  # is what causes a load-test client to reconnect on every failure,
  # which 1:1 multiplies outbound TCP and can drive Bandit's listen
  # backlog to overflow (`:etimedout` on subsequent connects).
  defp handle_upstream_error(parsed, state, status, reason) do
    framing = Http1RequestParser.body_framing(parsed)

    if framing == :no_body and keep_alive?(parsed) do
      case send_error_status(state.inbound, status) do
        :ok ->
          state = drop_upstream(state)
          loop(state)

        {:error, _} ->
          {:error, reason}
      end
    else
      send_error(state.inbound, status)
      {:error, reason}
    end
  end

  # Send a status response to the inbound that does NOT include
  # `Connection: close` and that is followed by `Content-Length: N\r\n\r\n`,
  # so the inbound parser can resync to read the next request.
  defp send_error_status(socket, status) do
    body = "Bad Gateway"

    bytes =
      "HTTP/1.1 #{status} Error\r\nContent-Length: #{byte_size(body)}\r\n\r\n#{body}"

    do_send(socket, bytes)
  end

  defp attempt_request(parsed, state) do
    head = parsed.raw_request_line <> parsed.raw_headers
    framing = Http1RequestParser.body_framing(parsed)
    t_start = System.monotonic_time(:microsecond)

    case do_send(state.upstream, head) do
      {:error, reason} when reason in [:closed, :epipe, :econnreset] ->
        # No body bytes consumed yet — caller can safely retry on a fresh
        # upstream socket.
        {:retry_with_fresh_upstream, reason}

      {:error, reason} ->
        {:error, reason}

      :ok ->
        t_after_head = System.monotonic_time(:microsecond)
        # Body bytes that arrived in the same inbound packet as the request head
        # are sitting in `state.pipeline_buffer`; hand them to the body tee so
        # they're forwarded to the upstream before reading more from inbound.
        # Length-framed framing accounts for them in the size budget; chunked
        # framing parses them as the start of the chunked stream. The body tee
        # returns any prefix bytes that exceeded the body size as `leftover` —
        # those are the start of the next pipelined request and must go back
        # into `pipeline_buffer` for the next iteration of `loop/1`.
        initial_body = state.pipeline_buffer
        state = %{state | pipeline_buffer: <<>>}

        case stream_body(state.inbound, state.upstream, framing, initial_body) do
          {:ok, req_body, leftover} ->
            state = %{state | pipeline_buffer: leftover}
            t_after_body = System.monotonic_time(:microsecond)

            case relay_response(state.upstream, state.inbound) do
              {:ok, response} ->
                t_after_relay = System.monotonic_time(:microsecond)

                phases = %{
                  send_head_us: t_after_head - t_start,
                  send_body_us: t_after_body - t_after_head,
                  relay_response_us: t_after_relay - t_after_body
                }

                {:ok, req_body, response, phases, state}

              {:error, reason} when reason in [:closed, :timeout, :etimedout] ->
                # Upstream half-closed after we sent the head but before it
                # produced a response. Safe to retry on a fresh upstream
                # IFF the request had no body — otherwise the inbound body
                # bytes have already been consumed and cannot be replayed.
                if framing == :no_body do
                  {:retry_with_fresh_upstream, {:relay_response, reason}}
                else
                  {:error, {:relay_response, reason}}
                end

              {:error, reason} ->
                {:error, {:relay_response, reason}}
            end

          {:error, reason} ->
            {:error, {:stream_body, reason}}
        end
    end
  end

  defp stream_body(inbound, upstream, framing, initial_data) do
    opts = [initial_data: initial_data]

    case Http1BodyTee.stream(inbound, upstream, framing, {:memory, @capture_max_bytes}, opts) do
      {:ok, captured, leftover} -> {:ok, captured || <<>>, leftover}
      {:error, _} = err -> err
    end
  end

  defp drop_upstream(state) do
    do_close(state.upstream)
    Process.put(:byte_faithful_upstream, nil)
    %{state | upstream: nil, upstream_addr: nil}
  end

  # --- response relay ---
  #
  # Read response head from upstream, send to inbound verbatim, then copy body
  # to inbound according to its framing. Bytes go through unmodified. Captured
  # status, headers map, and body buffer are returned for recording — capture
  # is purely additive and never affects what is written to the inbound socket.

  defp relay_response(upstream, inbound) do
    t0 = System.monotonic_time(:microsecond)

    case read_response_head(upstream, <<>>) do
      {:ok, head_bytes, framing, status, headers_map, body_carryover} ->
        t_after_head_read = System.monotonic_time(:microsecond)

        with :ok <- do_send(inbound, head_bytes) do
          t_after_head_send = System.monotonic_time(:microsecond)
          captured0 = clamp(body_carryover)

          result =
            case framing do
              :no_body -> {:ok, captured0}
              {:length, n} -> copy_bytes(upstream, inbound, n, captured0)
              :chunked -> copy_chunked(upstream, inbound, <<>>, captured0)
              :until_close -> copy_until_close(upstream, inbound, captured0)
            end

          case result do
            {:ok, body_bin} ->
              if status == 100 do
                # 100 Continue is informational; the real response follows.
                relay_response(upstream, inbound)
              else
                upstream_keep_alive? = response_keep_alive?(headers_map)
                t_end = System.monotonic_time(:microsecond)

                phases = %{
                  upstream_head_us: t_after_head_read - t0,
                  send_head_to_client_us: t_after_head_send - t_after_head_read,
                  body_copy_us: t_end - t_after_head_send
                }

                {:ok,
                 %{
                   status: status,
                   headers: headers_map,
                   body: body_bin,
                   upstream_keep_alive?: upstream_keep_alive?,
                   relay_phases: phases
                 }}
              end

            err ->
              err
          end
        end

      {:error, _} = err ->
        err
    end
  end

  # If upstream says `Connection: close` (or omits keep-alive on HTTP/1.0)
  # we must drop our cached socket; the next request through this same
  # inbound connection would otherwise fail on a half-closed peer and incur
  # a wasted round-trip + retry. Defaults to true for HTTP/1.1 responses
  # without Connection: close.
  defp response_keep_alive?(headers_map) do
    case Map.get(headers_map, "connection") do
      nil ->
        true

      v when is_binary(v) ->
        tokens =
          v
          |> String.downcase()
          |> String.split(",")
          |> Enum.map(&String.trim/1)

        not Enum.member?(tokens, "close")
    end
  end

  defp read_response_head(socket, acc) do
    case do_recv(socket) do
      {:ok, bytes} ->
        acc = acc <> bytes

        case :binary.match(acc, "\r\n\r\n") do
          {pos, _len} ->
            head = binary_part(acc, 0, pos + 4)
            rest = binary_part(acc, pos + 4, byte_size(acc) - pos - 4)
            {framing, status, headers_map} = parse_response_framing(head)
            framing = adjust_framing_with_rest(framing, byte_size(rest))
            {:ok, head <> rest, framing, status, headers_map, rest}

          :nomatch ->
            if byte_size(acc) > 256 * 1024 do
              {:error, :response_head_too_large}
            else
              read_response_head(socket, acc)
            end
        end

      {:error, _} = err ->
        err
    end
  end

  defp adjust_framing_with_rest({:length, n}, rest_size) when rest_size <= n,
    do: {:length, n - rest_size}

  defp adjust_framing_with_rest({:length, _n}, _rest_size),
    do: {:length, 0}

  defp adjust_framing_with_rest(other, _rest_size), do: other

  defp parse_response_framing(head_bytes) do
    [status_line | header_lines] =
      head_bytes
      |> String.trim_trailing("\r\n\r\n")
      |> String.split("\r\n")

    status =
      case Regex.run(~r/^HTTP\/\d\.\d (\d{3})/, status_line) do
        [_, code] -> String.to_integer(code)
        _ -> 0
      end

    pairs =
      Enum.map(header_lines, fn line ->
        case String.split(line, ":", parts: 2) do
          [k, v] -> {String.downcase(String.trim(k)), String.trim(v)}
          _ -> {"", ""}
        end
      end)

    framing =
      cond do
        status in [204, 304] or div(status, 100) == 1 -> :no_body
        chunked_response?(pairs) -> :chunked
        cl = content_length(pairs) -> {:length, cl}
        true -> :until_close
      end

    {framing, status, headers_pairs_to_map(pairs)}
  end

  # Build a map for the recorder. Most headers are joined with ", " on
  # duplicate; Set-Cookie is kept as a list because cookie attributes may
  # legitimately contain commas (HttpExchangeRecorder.normalize_response_headers
  # follows the same convention).
  defp headers_pairs_to_map(pairs) do
    Enum.reduce(pairs, %{}, fn
      {"", _}, acc ->
        acc

      {"set-cookie", v}, acc ->
        Map.update(acc, "set-cookie", [v], fn
          list when is_list(list) -> list ++ [v]
          existing -> [existing, v]
        end)

      {k, v}, acc ->
        Map.update(acc, k, v, fn existing -> existing <> ", " <> v end)
    end)
  end

  defp chunked_response?(headers) do
    case Enum.find(headers, fn {k, _} -> k == "transfer-encoding" end) do
      {_, v} -> String.downcase(v) |> String.contains?("chunked")
      nil -> false
    end
  end

  defp content_length(headers) do
    case Enum.find(headers, fn {k, _} -> k == "content-length" end) do
      {_, v} ->
        case Integer.parse(String.trim(v)) do
          {n, _} when n >= 0 -> n
          _ -> nil
        end

      nil ->
        nil
    end
  end

  defp copy_bytes(_from, _to, 0, captured), do: {:ok, captured}

  defp copy_bytes(from, to, n, captured) do
    case do_recv(from, min(n, 65_536)) do
      {:ok, bytes} ->
        case do_send(to, bytes) do
          :ok ->
            copy_bytes(from, to, n - byte_size(bytes), append_capture(captured, bytes))

          err ->
            err
        end

      err ->
        err
    end
  end

  # Streams a chunked-encoded body from `from` to `to` until the
  # `0\r\n\r\n` terminator is observed in the byte stream (terminator may
  # span recv boundaries — we keep a small trailing window).
  defp copy_chunked(from, to, tail, captured) do
    case do_recv(from) do
      {:ok, bytes} ->
        case do_send(to, bytes) do
          :ok ->
            window = binary_tail(tail <> bytes, 5)
            captured = append_capture(captured, bytes)

            if window == "0\r\n\r\n" do
              {:ok, captured}
            else
              copy_chunked(from, to, window, captured)
            end

          err ->
            err
        end

      err ->
        err
    end
  end

  defp binary_tail(bin, n) when byte_size(bin) <= n, do: bin
  defp binary_tail(bin, n), do: binary_part(bin, byte_size(bin) - n, n)

  defp copy_until_close(from, to, captured) do
    case do_recv(from) do
      {:ok, bytes} ->
        case do_send(to, bytes) do
          :ok -> copy_until_close(from, to, append_capture(captured, bytes))
          err -> err
        end

      {:error, :closed} ->
        {:ok, captured}

      err ->
        err
    end
  end

  defp append_capture(acc, bytes) do
    remaining = @capture_max_bytes - byte_size(acc)

    cond do
      remaining <= 0 -> acc
      byte_size(bytes) <= remaining -> acc <> bytes
      true -> acc <> binary_part(bytes, 0, remaining)
    end
  end

  defp clamp(bin) when byte_size(bin) <= @capture_max_bytes, do: bin
  defp clamp(bin), do: binary_part(bin, 0, @capture_max_bytes)

  # --- upstream connection management ---

  defp ensure_upstream(%{upstream: nil} = state, parsed) do
    {host, port} = upstream_target(parsed)

    cond do
      host == "" ->
        {:error, :missing_host}

      self_loop?(host, port) ->
        # Forwarding to (loopback, our own listen port) would fork-bomb the
        # proxy via accept→reparse→reconnect. Refuse instead.
        emit_upstream_event(:self_loop_refused, host, port)

        Logger.warning("ByteFaithfulForward: refusing self-loop forward to #{host}:#{port}")

        {:error, :self_loop}

      true ->
        do_open_upstream(state, host, port)
    end
  end

  defp ensure_upstream(%{upstream_addr: {host, port}} = state, parsed) do
    {req_host, req_port} = upstream_target(parsed)

    if {req_host, req_port} == {host, port} do
      emit_upstream_event(:reuse, host, port)
      {:ok, state}
    else
      emit_upstream_event(:host_change_close, host, port)
      do_close(state.upstream)
      Process.put(:byte_faithful_upstream, nil)
      ensure_upstream(%{state | upstream: nil, upstream_addr: nil}, parsed)
    end
  end

  defp do_open_upstream(state, host, port) do
    # Upstream transport mirrors inbound transport: TLS inbound (CONNECT-MITM)
    # → TLS upstream; plaintext inbound → plaintext upstream. This preserves
    # the original target authority's scheme end-to-end (FR-019b).
    case transport(state.inbound) do
      :tls -> do_open_upstream_tls(state, host, port)
      _ -> do_open_upstream_tcp(state, host, port)
    end
  end

  defp do_open_upstream_tcp(state, host, port) do
    # SO_LINGER {true, 0}: when we close the socket, the OS sends RST instead
    # of FIN-ACK and the source ephemeral port is released immediately
    # (skipping TIME_WAIT). Critical for the byte-faithful path because the
    # 1:1 inbound:outbound design churns outbound sockets fast — without
    # this, ephemeral ports backlog into TIME_WAIT and connect() starts
    # returning :eaddrnotavail under sustained load. Safe because we only
    # close after the full HTTP response is received and forwarded; nothing
    # is in flight at close time.
    opts = [
      :binary,
      {:active, false},
      {:packet, :raw},
      {:linger, {true, 0}}
    ]

    case :gen_tcp.connect(
           String.to_charlist(host),
           port,
           opts,
           @upstream_connect_timeout
         ) do
      {:ok, socket} ->
        emit_upstream_event(:fresh_open, host, port)
        Process.put(:byte_faithful_upstream, socket)
        {:ok, %{state | upstream: socket, upstream_addr: {host, port}}}

      {:error, reason} = err ->
        emit_upstream_event(:connect_failed, host, port, %{reason: reason})
        err
    end
  end

  defp do_open_upstream_tls(state, host, port) do
    # FR-019b: reuse the tenant's existing TLS settings (CA bundle, hostname
    # verification, SNI) — same source the parse-and-reserialize path uses.
    # ALPN is fixed to http/1.1 because the byte-faithful path does not
    # bridge to HTTP/2 (FR-016).
    #
    # Handshake performance options mirror `mint_http2_pool.ex` so byte-faithful
    # connections amortize handshake cost the same way the Mint pool does:
    # `session_tickets: :auto` (TLS 1.3 ticket-based resumption) and
    # `reuse_sessions: true` (TLS 1.2 session-id resumption) let repeated
    # connections to the same upstream skip the full handshake. Buffer / nodelay
    # tuning matches the parse-reserialize path so the comparison isolates the
    # parse-vs-forward cost rather than transport setup differences.
    base_opts = [
      :binary,
      {:active, false},
      {:packet, :raw},
      {:linger, {true, 0}},
      {:alpn_advertised_protocols, ["http/1.1"]},
      {:server_name_indication, String.to_charlist(host)},
      {:versions, [:"tlsv1.3", :"tlsv1.2"]},
      {:session_tickets, :auto},
      {:reuse_sessions, true},
      {:sndbuf, 256 * 1024},
      {:recbuf, 256 * 1024},
      {:nodelay, true}
    ]

    tenant_opts =
      case state.tenant_id do
        nil ->
          []

        tenant_id ->
          case ReactiveProxy.SSL.CertificateVerifier.get_ssl_options(tenant_id, host) do
            {:ok, opts} ->
              opts

            {:error, reason} ->
              Logger.warning(
                "[byte-faithful] tenant TLS options unavailable for #{tenant_id}/#{host}: #{inspect(reason)} — falling back to verify_none"
              )

              [{:verify, :verify_none}]
          end
      end

    opts = base_opts ++ tenant_opts

    case :ssl.connect(
           String.to_charlist(host),
           port,
           opts,
           @upstream_connect_timeout
         ) do
      {:ok, socket} ->
        emit_upstream_event(:fresh_open_tls, host, port)
        Process.put(:byte_faithful_upstream, socket)
        {:ok, %{state | upstream: socket, upstream_addr: {host, port}}}

      {:error, reason} = err ->
        emit_upstream_event(:connect_failed_tls, host, port, %{reason: reason})
        err
    end
  end

  defp parse_authority(authority) when is_binary(authority) do
    case String.split(authority, ":", parts: 2) do
      [host, port_s] ->
        case Integer.parse(port_s) do
          {p, _} -> {host, p}
          _ -> {host, 80}
        end

      [host] ->
        {host, 80}
    end
  end

  # Pick the upstream {host, port} for this request.
  #
  # When the request line is in absolute-URI form (proxy-style:
  # `GET http://target/path HTTP/1.1`), the request target IS the routing
  # target — RFC 7230 §5.3.2 makes it authoritative for proxies. The
  # `Host:` header may legitimately differ; e.g. Mint's UnsafeProxy emits
  # the proxy's own address as the Host header, which would loop us back
  # to ourselves if used.
  #
  # For origin-form requests (`GET /path HTTP/1.1`), only the Host header
  # tells us where to forward.
  defp upstream_target(parsed) do
    case parsed.request_target_authority do
      {host, port} when is_binary(host) and is_integer(port) and port > 0 ->
        {host, port}

      _ ->
        # Inside a TLS-terminated CONNECT-MITM tunnel, the CONNECT target
        # authority (e.g. `httpbin.org:443`) IS the authoritative upstream
        # — the inner request line is path-only and the Host header
        # typically omits the port. Use the explicit authority opt when
        # present; otherwise fall back to parsing the Host header.
        case Process.get(:byte_faithful_upstream_authority) do
          {host, port} when is_binary(host) and is_integer(port) and port > 0 ->
            {host, port}

          _ ->
            parse_authority(parsed.host)
        end
    end
  end

  # The proxy listens on `:port` from `:reactive_proxy` config (default 8888).
  # Forwarding to (loopback host, listen port) would create a fork-bomb where
  # the proxy connects to itself. Reject all variants of "this host" — the
  # explicit loopback addresses and `localhost`. Cached at module-attribute
  # level via `proxy_listen_port/0`.
  defp self_loop?(host, port) do
    port == proxy_listen_port() and loopback_host?(host)
  end

  defp loopback_host?(host) do
    h = String.downcase(host)
    h in ["localhost", "127.0.0.1", "::1", "[::1]", "0.0.0.0"]
  end

  defp proxy_listen_port do
    case Process.get(:byte_faithful_listen_port) do
      nil ->
        port =
          Application.get_env(:reactive_proxy, :proxy, [])
          |> Keyword.get(:port, 8888)

        Process.put(:byte_faithful_listen_port, port)
        port

      port ->
        port
    end
  end

  # --- recording ---
  #
  # Wrapped in try/rescue so a recorder failure never affects forwarding.
  # The wire bytes have already been sent at this point — capture is purely
  # observational.

  defp safe_record(parsed, req_body, response, ctx) do
    try do
      do_record(parsed, req_body, response, ctx)
    rescue
      e ->
        Logger.error(
          "ByteFaithfulForward: failed to record exchange: #{inspect(e)}\n" <>
            Exception.format_stacktrace(__STACKTRACE__)
        )
    end
  end

  defp do_record(parsed, req_body, response, ctx) do
    %{state: state, requested_at: requested_at, response_time_us: response_time_us} = ctx
    {path, query_params} = split_path_and_query(parsed.path)
    request_headers_map = headers_list_to_map(parsed.headers)

    prepared_request = %{
      # MUST be UUIDv7 — `http_exchanges` is range-partitioned by `id` with
      # bounds derived from UUIDv7 timestamps. Random UUIDv4 ids fall into
      # the per-tenant `_default` partition that the LiveView queries don't
      # read, making byte-faithful traffic invisible after refresh.
      record_id: Uniq.UUID.uuid7(),
      method: parsed.method |> Atom.to_string() |> String.upcase(),
      url: build_request_url(parsed, path),
      headers: request_headers_map,
      query_params: query_params,
      body: req_body,
      client_ip: state.client_ip,
      user_agent: Map.get(request_headers_map, "user-agent"),
      requested_at: requested_at,
      user_id: Map.get(state.auth_info, :proxy_user_id),
      proxy_user_id: Map.get(state.auth_info, :proxy_user_id),
      tenant_id: state.tenant_id,
      auth_method: Map.get(state.auth_info, :method),
      auth_ip: state.client_ip,
      client_protocol: format_http_version(parsed.http_version),
      forwarding_mode: :byte_faithful,
      record_execution: false,
      original_body_size: byte_size(req_body),
      # Plumbed through `maybe_dispatch_byte_faithful_ssl/7` (HTTPS) and the
      # plain-TCP dispatcher when present on the auth_info. The
      # `connection_recording_h2_test` HTTPS-CONNECT case asserts this is set.
      inbound_connection_id: Map.get(state.auth_info, :inbound_connection_id),
      request_trailing_headers: []
    }

    response_struct = %ReactiveProxy.Proxy.Response{
      status: response.status,
      headers: response.headers,
      body: response.body,
      trailers: [],
      private: upstream_tls_private(state)
    }

    HttpExchangeRecorder.record_exchange_async(
      prepared_request,
      response_struct,
      response_time_us
    )
  end

  # T059 / FR-019b recording metadata: when the upstream leg used TLS,
  # populate `response.private` with the same fields the parse-reserialize
  # path uses (`alpn_protocol`, `protocol_negotiated`). The recorder reads
  # these via `extract_protocol_info/1` and writes them onto the
  # `http_exchange` row. No schema changes — these attributes already
  # exist on the resource.
  defp upstream_tls_private(%{upstream: upstream}) when not is_nil(upstream) do
    case transport(upstream) do
      :tls ->
        case :ssl.negotiated_protocol(upstream) do
          {:ok, proto} when is_binary(proto) ->
            %{alpn_protocol: proto, protocol_negotiated: true}

          _ ->
            %{alpn_protocol: nil, protocol_negotiated: false}
        end

      _ ->
        %{}
    end
  rescue
    # Closed/torn-down sockets can raise on `:ssl.negotiated_protocol/1`;
    # recording is best-effort and must never break forwarding.
    _ -> %{}
  end

  defp upstream_tls_private(_state), do: %{}

  # Mock recording — separate from `do_record/4` because mocks use the
  # `record_mock_exchange_async/1` API (flat exchange-data shape, runs through
  # `ExchangeBuffer` with mock-specific test-execution attribution) rather
  # than `record_exchange_async/3` which builds a prepared_request snapshot.
  defp safe_record_test_executor_mock(
         parsed,
         state,
         mock_response,
         response,
         requested_at,
         response_time_us
       ) do
    try do
      do_record_test_executor_mock(
        parsed,
        state,
        mock_response,
        response,
        requested_at,
        response_time_us
      )
    rescue
      e ->
        Logger.error(
          "ByteFaithfulForward: failed to record mock exchange: #{inspect(e)}\n" <>
            Exception.format_stacktrace(__STACKTRACE__)
        )
    end
  end

  defp do_record_test_executor_mock(
         parsed,
         state,
         mock_response,
         response,
         requested_at,
         response_time_us
       ) do
    {path, query_params} = split_path_and_query(parsed.path)
    request_headers_map = headers_list_to_map(parsed.headers)
    metadata = Map.get(mock_response, :metadata, %{})

    response_content_type =
      response.headers
      |> flatten_response_headers()
      |> Enum.find_value(fn {k, v} ->
        if String.downcase(k) == "content-type", do: v
      end)

    response_body_fields = build_response_body_fields(response.body)

    exchange_data =
      %{
        method: parsed.method |> Atom.to_string() |> String.upcase(),
        url: build_request_url(parsed, path),
        request_headers: request_headers_map,
        query_params: query_params,
        request_text_body: nil,
        request_binary_body: nil,
        request_body_file_path: nil,
        request_content_type: Map.get(request_headers_map, "content-type"),
        request_body_size: 0,
        request_storage_type: :inline,
        request_is_truncated: false,
        client_ip: state.client_ip,
        user_agent: Map.get(request_headers_map, "user-agent"),
        requested_at: requested_at,
        auth_method: Map.get(state.auth_info, :method),
        auth_ip: state.client_ip,
        status_code: response.status,
        response_headers: normalize_response_headers_map(response.headers),
        response_content_type: response_content_type,
        response_is_truncated: false,
        response_time_us: response_time_us,
        responded_at: DateTime.utc_now(),
        test_executed: true,
        executed_test_id: Map.get(metadata, :test_id),
        test_execution_id: Map.get(metadata, :test_execution_id),
        test_assertion_failed: Map.get(metadata, :assertion_failed, false),
        client_protocol: format_http_version(parsed.http_version),
        protocol_version: format_http_version(parsed.http_version),
        protocol_negotiated: false,
        forwarding_mode: :mock,
        tenant_id: state.tenant_id,
        proxy_user_id: Map.get(state.auth_info, :proxy_user_id)
      }
      |> Map.merge(response_body_fields)

    HttpExchangeRecorder.record_mock_exchange_async(exchange_data)
  end

  defp build_response_body_fields({:stream_file, file_path, size}) do
    %{
      response_text_body: nil,
      response_binary_body: nil,
      response_body_file_path: file_path,
      response_body_size: size || 0,
      response_storage_type: :file
    }
  end

  defp build_response_body_fields(body) do
    body_bin = if is_binary(body), do: body, else: to_string(body || "")

    %{
      response_text_body: body_bin,
      response_binary_body: nil,
      response_body_file_path: nil,
      response_body_size: byte_size(body_bin),
      response_storage_type: :inline
    }
  end

  # Take the first value from list-valued headers (Plug-style) so the stored
  # response_headers map matches what `record_mock_exchange/7` in
  # `HttpProxyServer` produces via `normalize_headers_for_storage/1`.
  defp normalize_response_headers_map(headers) when is_map(headers) do
    headers
    |> Enum.map(fn
      {k, [first | _]} -> {k, first}
      {k, v} when is_binary(v) -> {k, v}
      {k, v} -> {k, to_string(v)}
    end)
    |> Map.new()
  end

  defp normalize_response_headers_map(headers) when is_list(headers) do
    Map.new(headers, fn {k, v} -> {k, v} end)
  end

  defp normalize_response_headers_map(_), do: %{}

  # The request target wins over the Host header for absolute-form requests
  # (RFC 7230 §5.3.2 — request target is authoritative for proxies; the Host
  # header may legitimately be the proxy's own address). Origin-form requests
  # have no request_target_authority, so fall back to Host.
  defp build_request_url(parsed, path) do
    authority =
      case parsed.request_target_authority do
        {host, port} when is_binary(host) and is_integer(port) and port > 0 ->
          "#{host}:#{port}"

        _ ->
          case Process.get(:byte_faithful_upstream_authority) do
            {host, port} when is_binary(host) and is_integer(port) and port > 0 ->
              "#{host}:#{port}"

            _ ->
              parsed.host
          end
      end

    current_scheme() <> "://" <> authority <> path
  end

  # Build the request shape that `RoutingRuleEngine.apply_with_decision/2`
  # expects (mirrors `apply_routing_rules/3` in `HttpProxyServer`). The
  # rule engine reads `:headers` as a map (string keys), `:host`, `:path`,
  # `:scheme`, `:port`, etc. The byte-faithful parser stores headers as a
  # list of tuples — convert here.
  defp build_rule_request(parsed, state) do
    {path, query_params} = split_path_and_query(parsed.path)
    headers_map = headers_list_to_map(parsed.headers)

    {host, port} =
      case parsed.request_target_authority do
        {h, p} when is_binary(h) and is_integer(p) ->
          {h, p}

        _ ->
          case Process.get(:byte_faithful_upstream_authority) do
            {h, p} when is_binary(h) and is_integer(p) and p > 0 -> {h, p}
            _ -> parse_host_port(parsed.host)
          end
      end

    scheme = current_scheme()
    url = "#{scheme}://#{authority(host, port)}#{parsed.path}"

    %{
      method: parsed.method |> Atom.to_string() |> String.upcase(),
      url: url,
      headers: headers_map,
      host: host,
      path: path,
      query_string: query_string(parsed.path),
      query_params: query_params,
      scheme: scheme,
      port: port,
      client_ip: state.client_ip,
      tenant_id: state.tenant_id,
      body: <<>>
    }
  end

  defp parse_host_port(host_header) when is_binary(host_header) do
    case String.split(host_header, ":", parts: 2) do
      [h, p] ->
        case Integer.parse(p) do
          {port, _} -> {h, port}
          :error -> {h, 80}
        end

      [h] ->
        {h, 80}
    end
  end

  defp parse_host_port(_), do: {"", 80}

  defp authority(host, 80), do: host
  defp authority(host, port), do: "#{host}:#{port}"

  defp query_string(full_path) do
    case String.split(full_path, "?", parts: 2) do
      [_] -> ""
      [_, q] -> q
    end
  end

  defp split_path_and_query(full_path) do
    case String.split(full_path, "?", parts: 2) do
      [path] -> {path, %{}}
      [path, query] -> {path, URI.decode_query(query)}
    end
  end

  defp headers_list_to_map(headers) do
    Enum.reduce(headers, %{}, fn {k, v}, acc ->
      key = String.downcase(k)
      Map.update(acc, key, v, fn existing -> existing <> ", " <> v end)
    end)
  end

  defp format_http_version({1, 0}), do: "HTTP/1.0"
  defp format_http_version({1, 1}), do: "HTTP/1.1"
  defp format_http_version(_), do: "HTTP/1.1"

  # --- mock response writer ---

  defp write_mock_response(inbound, mock) do
    bytes =
      case mock do
        bin when is_binary(bin) ->
          bin

        %{status: status, headers: headers, body: body} ->
          serialize_mock(status, headers, body)

        _ ->
          "HTTP/1.1 200 OK\r\nContent-Length: 0\r\n\r\n"
      end

    do_send(inbound, bytes)
  end

  defp serialize_mock(status, headers, body) do
    body_bin = body || ""

    header_block =
      headers
      |> Enum.map(fn {k, v} -> "#{k}: #{v}\r\n" end)
      |> IO.iodata_to_binary()

    cl = "Content-Length: #{byte_size(body_bin)}\r\n"

    "HTTP/1.1 #{status} OK\r\n" <> header_block <> cl <> "\r\n" <> body_bin
  end

  # Serialize a prepared `Response` struct to the inbound socket. Headers may
  # be either a flat `%{name => value}` map or `%{name => [value, …]}` (Plug-
  # style). For inline bodies, emits `Content-Length`; for file-backed bodies
  # (`{:stream_file, path, size}` from `TestExecutor`), emits `Transfer-
  # Encoding: chunked` and streams the file in 64 KB chunks. Skips any
  # supplied `content-length`/`transfer-encoding` from the source headers —
  # we always emit our own framing based on the actual body shape.
  @file_stream_chunk_size 64 * 1024

  defp write_response_struct(inbound, response) do
    status = response.status || 200

    headers =
      response.headers
      |> flatten_response_headers()
      |> Enum.reject(fn {k, _} ->
        d = String.downcase(k)
        d == "content-length" or d == "transfer-encoding"
      end)

    header_block =
      headers
      |> Enum.map(fn {k, v} -> "#{k}: #{v}\r\n" end)
      |> IO.iodata_to_binary()

    case response.body do
      {:stream_file, path, _size} ->
        head =
          "HTTP/1.1 #{status} OK\r\n" <>
            header_block <>
            "Transfer-Encoding: chunked\r\n\r\n"

        with :ok <- do_send(inbound, head),
             :ok <- stream_file_chunked(inbound, path) do
          :ok
        end

      body ->
        body_bin = if is_binary(body), do: body, else: to_string(body || "")

        bytes =
          "HTTP/1.1 #{status} OK\r\n" <>
            header_block <>
            "Content-Length: #{byte_size(body_bin)}\r\n\r\n" <>
            body_bin

        do_send(inbound, bytes)
    end
  end

  defp stream_file_chunked(inbound, path) do
    case File.open(path, [:read, :binary, :raw]) do
      {:ok, file} ->
        try do
          :ok = stream_file_chunks(file, inbound)
          do_send(inbound, "0\r\n\r\n")
        after
          File.close(file)
        end

      {:error, reason} ->
        Logger.error(
          "ByteFaithfulForward: failed to open mock body file #{path}: #{inspect(reason)}"
        )

        do_send(inbound, "0\r\n\r\n")
    end
  end

  defp stream_file_chunks(file, inbound) do
    case IO.binread(file, @file_stream_chunk_size) do
      :eof ->
        :ok

      {:error, reason} ->
        Logger.error("ByteFaithfulForward: error reading mock body chunk: #{inspect(reason)}")
        :ok

      data when is_binary(data) ->
        chunk = [Integer.to_string(byte_size(data), 16), "\r\n", data, "\r\n"]

        case do_send(inbound, IO.iodata_to_binary(chunk)) do
          :ok -> stream_file_chunks(file, inbound)
          err -> err
        end
    end
  end

  defp flatten_response_headers(headers) when is_map(headers) do
    Enum.flat_map(headers, fn
      {k, values} when is_list(values) -> Enum.map(values, &{to_string(k), to_string(&1)})
      {k, v} -> [{to_string(k), to_string(v)}]
    end)
  end

  defp flatten_response_headers(headers) when is_list(headers) do
    Enum.map(headers, fn {k, v} -> {to_string(k), to_string(v)} end)
  end

  defp flatten_response_headers(_), do: []

  # --- helpers ---

  defp keep_alive?(parsed) do
    cond do
      :close in parsed.connection_tokens -> false
      parsed.http_version == {1, 0} -> :"keep-alive" in parsed.connection_tokens
      true -> true
    end
  end

  defp send_error(socket, status) do
    body = "Bad Gateway"

    bytes =
      "HTTP/1.1 #{status} Error\r\nContent-Length: #{byte_size(body)}\r\nConnection: close\r\n\r\n#{body}"

    _ = do_send(socket, bytes)
    :ok
  end

  # --- telemetry ---
  #
  # Events emitted by this module:
  #
  #   * [:reactive_proxy, :byte_faithful, :upstream]
  #       Measurements: %{count: 1}
  #       Metadata:     %{event: atom, host: binary | nil, port: integer | nil, ...}
  #       event ∈ [:fresh_open, :reuse, :host_change_close, :retry_after_stale,
  #                :close_observed, :self_loop_refused, :connect_failed]
  #
  #   * [:reactive_proxy, :byte_faithful, :request, :stop]
  #       Measurements: %{duration: microseconds, request_body_bytes,
  #                       response_body_bytes}
  #       Metadata:     %{method, status, http_version, host, port}
  #
  #   * [:reactive_proxy, :byte_faithful, :request, :error]
  #       Measurements: %{duration: microseconds}
  #       Metadata:     %{kind, reason, method, host, port}

  defp emit_upstream_event(event, host, port, extra \\ %{}) do
    :telemetry.execute(
      [:reactive_proxy, :byte_faithful, :upstream],
      %{count: 1},
      Map.merge(%{event: event, host: host, port: port}, extra)
    )
  end

  defp emit_upstream_close_observed(%{upstream_addr: {host, port}}) do
    emit_upstream_event(:close_observed, host, port)
  end

  defp emit_upstream_close_observed(_), do: :ok

  defp emit_request_stop(parsed, req_body, response, duration_us, phases) do
    {host, port} = upstream_target(parsed)
    relay_phases = Map.get(response, :relay_phases, %{})

    measurements =
      %{
        duration: duration_us,
        request_body_bytes: byte_size(req_body),
        response_body_bytes: byte_size(response.body)
      }
      |> Map.merge(phases)
      |> Map.merge(relay_phases)

    :telemetry.execute(
      [:reactive_proxy, :byte_faithful, :request, :stop],
      measurements,
      %{
        method: parsed.method,
        status: response.status,
        http_version: parsed.http_version,
        host: host,
        port: port
      }
    )
  end

  defp emit_request_error(parsed, kind, reason, started_us) do
    {host, port} = upstream_target(parsed)

    :telemetry.execute(
      [:reactive_proxy, :byte_faithful, :request, :error],
      %{duration: System.monotonic_time(:microsecond) - started_us},
      %{
        kind: kind,
        reason: reason,
        method: parsed.method,
        host: host,
        port: port
      }
    )
  end

  # --- socket abstraction (gen_tcp + ssl + mock) ---

  defp do_recv(socket), do: do_recv(socket, 0, @recv_timeout)
  defp do_recv(socket, len), do: do_recv(socket, len, @recv_timeout)

  defp do_recv({:mock, pid}, len, timeout) do
    GenServer.call(pid, {:recv, len, timeout}, timeout + 1_000)
  end

  defp do_recv(socket, len, timeout) when is_tuple(socket) and elem(socket, 0) == :sslsocket,
    do: :ssl.recv(socket, len, timeout)

  defp do_recv(socket, len, timeout), do: :gen_tcp.recv(socket, len, timeout)

  defp do_send({:mock, pid}, data), do: GenServer.call(pid, {:send, data})

  defp do_send(socket, data) when is_tuple(socket) and elem(socket, 0) == :sslsocket,
    do: :ssl.send(socket, data)

  defp do_send(socket, data), do: :gen_tcp.send(socket, data)

  defp do_close(nil), do: :ok
  defp do_close({:mock, _pid}), do: :ok

  defp do_close(socket) when is_tuple(socket) and elem(socket, 0) == :sslsocket,
    do: :ssl.close(socket)

  defp do_close(socket), do: :gen_tcp.close(socket)

  @doc false
  @spec transport(socket) :: transport
  def transport({:mock, _}), do: :mock

  def transport(socket) when is_tuple(socket) and elem(socket, 0) == :sslsocket, do: :tls

  def transport(_), do: :tcp
end
