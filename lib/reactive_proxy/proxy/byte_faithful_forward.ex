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
  alias ReactiveProxy.BodyStorage
  alias ReactiveProxy.Proxy.BodyTee
  alias ReactiveProxy.Proxy.Streaming.Forwarder, as: StreamingForwarder
  alias ReactiveProxy.Proxy.Streaming.Http1BodyTee
  alias ReactiveProxy.Proxy.Streaming.Http1RequestParser
  alias ReactiveProxy.Proxy.Streaming.InspectionBuffer
  alias ReactiveProxy.Proxy.HttpExchangeRecorder
  alias ReactiveProxy.Proxy.RoutingRuleEngine
  alias ReactiveProxy.Proxy.WebSocketRecorder

  @recv_timeout 30_000
  @keep_alive_idle_timeout 5_000
  @upstream_connect_timeout 10_000
  @max_request_bytes 1_048_576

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

    # Defensive: byte-faithful reads raw bytes via `:gen_tcp.recv` /
    # `:ssl.recv`. If a prior code path left the inbound socket in
    # `packet: :http_bin` mode (the parse-reserialize handler does
    # this), `recv/2` returns `{:http_request, ...}` tuples instead of
    # binaries and the request loop crashes on `byte_size/1`. Force
    # raw mode here so the contract is unconditional.
    _ =
      case transport(inbound_socket) do
        :tcp -> :inet.setopts(inbound_socket, packet: :raw)
        :tls -> :ssl.setopts(inbound_socket, packet: :raw)
        :mock -> :ok
      end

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
    # Outbound recording is closed FIRST (still has access to the
    # record id in process dict), then the socket itself.
    maybe_record_outbound_close(:normal)

    case Process.get(:byte_faithful_upstream) do
      nil -> :ok
      socket -> do_close(socket)
    end
  end

  ## ── outbound connection recording ─────────────────────────────────────
  #
  # The byte-faithful path uses raw `:gen_tcp.connect` / `:ssl.connect`
  # rather than a Mint pool, so it bypasses MintHttp1Pool's outbound
  # recording. We hook ConnectionRecorder directly here so the live
  # monitor's outbound view shows BFF connections too.

  defp record_outbound_open_for_bff(socket, transport, host, port, tenant_id) do
    {tls_version, cipher_suite, alpn} = bff_tls_info(socket, transport)

    id =
      ReactiveProxy.Proxy.ConnectionRecorder.record_outbound_open(%{
        pool_type: :byte_faithful,
        host: host,
        port: port,
        connection_type: bff_connection_type(transport),
        tenant_id: tenant_id,
        tls_version: tls_version,
        cipher_suite: cipher_suite,
        alpn_protocol: alpn
      })

    Process.put(:byte_faithful_outbound_record_id, id)
    Process.put(:byte_faithful_outbound_request_count, 0)
    :ok
  end

  defp maybe_record_outbound_close(reason) do
    case Process.get(:byte_faithful_outbound_record_id) do
      nil ->
        :ok

      id ->
        ReactiveProxy.Proxy.ConnectionRecorder.record_outbound_close(id, reason, %{
          tenant_id: Process.get(:byte_faithful_outbound_tenant_id),
          request_count: Process.get(:byte_faithful_outbound_request_count, 0)
        })

        Process.delete(:byte_faithful_outbound_record_id)
        Process.delete(:byte_faithful_outbound_request_count)
        Process.delete(:byte_faithful_outbound_tenant_id)
        :ok
    end
  end

  defp bff_connection_type(:tls), do: :https1
  defp bff_connection_type(_), do: :http

  defp bff_tls_info(_socket, :tcp), do: {nil, nil, nil}

  defp bff_tls_info(socket, :tls) do
    case :ssl.connection_information(socket, [
           :protocol,
           :selected_cipher_suite,
           :alpn_negotiated_protocol
         ]) do
      {:ok, info} ->
        proto =
          case info[:protocol] do
            nil -> nil
            :"tlsv1.3" -> "TLSv1.3"
            :"tlsv1.2" -> "TLSv1.2"
            other -> to_string(other)
          end

        cipher =
          case info[:selected_cipher_suite] do
            %{cipher: c} -> to_string(c)
            c when is_atom(c) -> to_string(c)
            _ -> nil
          end

        alpn =
          case info[:alpn_negotiated_protocol] do
            b when is_binary(b) -> b
            :undefined -> nil
            _ -> nil
          end

        {proto, cipher, alpn}

      _ ->
        {nil, nil, nil}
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
    cond do
      websocket_upgrade?(parsed) and not ws_inbound_allowed?(state) ->
        emit_ws_refused(state)
        send_protocol_refused(state.inbound, :protocol_not_allowed)
        :ok

      true ->
        case check_protocol_policy(state) do
          :ok ->
            do_handle_request(parsed, state)

          {:error, reason} ->
            # `BridgePolicy` already logged the warning. Mirror legacy
            # `HttpProxyServer.determine_error_status/1`: outbound or
            # bridge refusal returns 403, not 502.
            emit_policy_refused(state, reason)
            send_protocol_refused(state.inbound, reason)
            :ok
        end
    end
  end

  # Match `WebSocketHandler.websocket_upgrade?/1` — a request only
  # counts as a WS upgrade when it carries Connection: upgrade +
  # Upgrade: websocket + Sec-WebSocket-Version + Sec-WebSocket-Key.
  # Without all four, the request is forwarded as plain HTTP (the
  # upstream may then 200 the partial-upgrade request as a regular
  # GET, which several `websocket_protocol_test.exs` cases exercise).
  defp websocket_upgrade?(%{upgrade: upgrade, headers: headers}) when is_binary(upgrade) do
    String.downcase(upgrade) |> String.contains?("websocket") and
      header_contains?(headers, "connection", "upgrade") and
      header_present?(headers, "sec-websocket-version") and
      header_present?(headers, "sec-websocket-key")
  end

  defp websocket_upgrade?(_), do: false

  defp header_contains?(headers, name, substring) do
    Enum.any?(headers, fn {k, v} ->
      String.downcase(to_string(k)) == name and
        String.downcase(to_string(v)) |> String.contains?(substring)
    end)
  end

  defp header_present?(headers, name) do
    Enum.any?(headers, fn {k, _} -> String.downcase(to_string(k)) == name end)
  end

  defp ws_inbound_allowed?(%{tenant_id: nil}), do: true

  defp ws_inbound_allowed?(state) do
    ws_protocol =
      case current_scheme() do
        "https" -> :wss
        _ -> :ws
      end

    state.tenant_id
    |> ReactiveProxy.Settings.get_allowed_inbound_protocols_set()
    |> MapSet.member?(ws_protocol)
  end

  defp emit_ws_refused(state) do
    ws_protocol =
      case current_scheme() do
        "https" -> :wss
        _ -> :ws
      end

    Logger.warning(
      "Protocol not allowed: tenant=#{state.tenant_id} protocol=#{ws_protocol} " <>
        "client_ip=#{state.client_ip}"
    )

    :telemetry.execute(
      [:reactive_proxy, :websocket, :rejected],
      %{count: 1},
      %{tenant_id: state.tenant_id, reason: :disabled, source: :byte_faithful}
    )
  end

  # Skip enforcement when we have no tenant context — defensively
  # mirrors the H1PoolForwarder skip.
  defp check_protocol_policy(%{tenant_id: nil}), do: :ok

  defp check_protocol_policy(state) do
    outbound_protocol =
      case current_scheme() do
        "https" -> :https1
        _ -> :http1
      end

    opts = [
      allowed_outbound_protocols_set:
        ReactiveProxy.Settings.get_allowed_outbound_protocols_set(state.tenant_id),
      inbound_protocol: "HTTP/1.1",
      protocol_bridging: ReactiveProxy.Settings.get_protocol_bridging(state.tenant_id),
      allowed_protocol_bridges:
        ReactiveProxy.Settings.get_allowed_protocol_bridges(state.tenant_id)
    ]

    ReactiveProxy.Proxy.BridgePolicy.check_outbound_policy(
      outbound_protocol,
      opts,
      state.tenant_id
    )
  end

  defp emit_policy_refused(state, reason) do
    :telemetry.execute(
      [:reactive_proxy, :streaming, :bridge, :refused],
      %{count: 1},
      %{tenant_id: state.tenant_id, reason: reason, source: :byte_faithful}
    )
  end

  defp send_protocol_refused(socket, reason) do
    body =
      case reason do
        :protocol_not_allowed -> "Outbound protocol not allowed for this tenant"
        :bridge_not_allowed -> "Protocol bridge not allowed for this tenant"
        _ -> "Forbidden"
      end

    bytes =
      "HTTP/1.1 403 Forbidden\r\n" <>
        "Content-Length: #{byte_size(body)}\r\n" <>
        "Connection: close\r\n\r\n" <> body

    _ = do_send(socket, bytes)
    :ok
  end

  defp do_handle_request(parsed, state) do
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
        # Phase B: when the path-selector says inspection_buffer: :allocate
        # and the body is length-framed and fits under the cap, pre-buffer
        # the body from inbound before contacting upstream. The captured
        # bytes feed both the inspection buffer (for matcher evaluation +
        # telemetry) and a forward-replay buffer (for sending to upstream
        # if no mock matches). On match the upstream is never contacted.
        case maybe_pre_buffer_body(parsed, state) do
          {:pre_buffered, body, matcher_body, leftover, ib, state} ->
            rule_request = Map.put(rule_request, :body, matcher_body)
            handle_request_with_body(parsed, state, rule_request, body, leftover, ib)

          # Body exceeded the inspection cap. We've captured a clean-
          # boundary prefix; the rest is still on the inbound socket.
          # Body matchers can't run (decoded view truncated) so we skip
          # the TestExecutor mock check entirely — step 5 will add
          # URL/header-only mock dispatch with body drain. The forward
          # path uses `send_prefix_then_stream` to keep the request on
          # the streaming codec rather than falling back to legacy.
          {:cap_exceeded, prefix, leftover, ib, resume, state} ->
            handle_request_over_cap(parsed, state, rule_request, prefix, leftover, ib, resume)

          {:no_pre_buffer, state} ->
            handle_request_without_body(parsed, state, rule_request)
        end
    end
  end

  defp handle_request_without_body(parsed, state, rule_request) do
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

  # Stash the captured prefix + resume framing in state so `attempt_request`
  # can send the prefix and stream the rest from inbound. Body matchers
  # cannot run on an over-cap body — the decoded view is truncated — but
  # URL/header-only mocks still get a chance via `TestExecutor.execute/2`
  # with `body=<<>>`. On match, drain the rest of the body so keep-alive
  # survives, then dispatch the mock.
  #
  # Spy-and-continue on over-cap is a documented v1.5 limitation: the
  # spy match falls through to streaming forward without spy semantics,
  # because we'd need to capture and rewrite the response and the request
  # body has already been partially consumed.
  defp handle_request_over_cap(parsed, state, rule_request, prefix, leftover, ib, resume) do
    state =
      state
      |> Map.put(:preloaded_prefix, prefix)
      |> Map.put(:preloaded_leftover, leftover)
      |> Map.put(:preloaded_inspection, ib)
      |> Map.put(:preloaded_resume, resume)

    case ReactiveProxy.Testing.TestExecutor.execute(rule_request, state.tenant_id) do
      {:ok, mock_response} ->
        case drain_remaining_body(state, resume) do
          :ok ->
            # The body-continuation bytes that pre_buffer returned as
            # `leftover` were just consumed by the drain. Clear so
            # `restore_pipeline_from_preload` resets `pipeline_buffer`
            # to <<>>, not back to the now-stale leftover.
            state = Map.put(state, :preloaded_leftover, <<>>)
            handle_test_executor_mock(parsed, state, mock_response)

          {:error, reason} ->
            Logger.warning(
              "ByteFaithfulForward: drain after over-cap mock failed: #{inspect(reason)}"
            )

            _ = finalize_inspection_buffer(ib)
            :ok
        end

      _ ->
        apply_rules_and_dispatch(parsed, state, rule_request)
    end
  end

  # Consume and discard the remainder of the inbound body after pre_buffer
  # captured the over-cap prefix. Used when a URL/header-only mock fires
  # mid-body — we have to read past the body terminator before the next
  # pipelined request can be parsed cleanly. `to: nil` + `:discard` makes
  # `Http1BodyTee.stream/5` send-nothing; the existing chunked / length
  # parsers handle the framing.
  defp drain_remaining_body(state, resume) do
    initial = Map.get(state, :preloaded_leftover) || <<>>
    opts = [initial_data: initial]

    case Http1BodyTee.stream(state.inbound, nil, resume, :discard, opts) do
      {:ok, _captured, _leftover} -> :ok
      {:ok, _captured, _leftover, _ib} -> :ok
      {:error, _} = err -> err
    end
  end

  defp handle_request_with_body(parsed, state, rule_request, body, leftover, ib) do
    # Stash the pre-buffered body + inspection buffer in state so that the
    # downstream forward path (attempt_request) can replay the body to
    # upstream without re-reading from inbound, and the InspectionBuffer
    # is finalized exactly once (telemetry fires from finalize).
    state =
      state
      |> Map.put(:preloaded_body, body)
      |> Map.put(:preloaded_leftover, leftover)
      |> Map.put(:preloaded_inspection, ib)

    case ReactiveProxy.Testing.TestExecutor.execute(rule_request, state.tenant_id) do
      {:ok, mock_response} ->
        handle_test_executor_mock(parsed, state, mock_response)

      {:spy_and_continue, _spy_info} ->
        Logger.debug("ByteFaithfulForward: spy matched, falling back to parse-reserialize")

        # The body was already drained from inbound into `body`; we must
        # re-prepend it to the raw bytes so the parse-reserialize handler
        # sees an intact request. The inspection buffer is released without
        # firing :buffered, since matcher evaluation moves to the legacy
        # path now.
        _ = release_inspection_buffer(ib)

        raw_bytes =
          parsed.raw_request_line <> parsed.raw_headers <> body <> leftover

        {:fallback, raw_bytes}

      _ ->
        apply_rules_and_dispatch(parsed, state, rule_request)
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

    # When mock dispatch followed a Phase B pre-buffered body, fire the
    # `:buffered` telemetry now (no upstream was contacted). The leftover
    # bytes carry any pipelined-next-request bytes back into the loop.
    state = finalize_preloaded_inspection(state)
    state = restore_pipeline_from_preload(state)

    if keep_alive?(parsed) do
      loop(state)
    else
      :ok
    end
  end

  defp apply_rules_and_dispatch(parsed, state, rule_request) do
    rule_opts = rule_engine_opts(state)

    case RoutingRuleEngine.apply_with_decision(rule_request, state.tenant_id, rule_opts) do
      {:unchanged, tracked, applied_rules} ->
        if any_has_response_transformations?(applied_rules) do
          # The streaming-stay path forwards the response head verbatim;
          # it has no hook to splice in response-side header add/remove.
          # Hand off to parse-reserialize, which applies response
          # transformations via `RoutingRuleEngine.apply_response_transformations/3`.
          fallback_for_response_transforms(parsed, state)
        else
          forward_unchanged(parsed, stash_rule_meta(state, tracked, applied_rules))
        end

      {:transformed, transformed, applied_rules} ->
        state = stash_rule_meta(state, transformed, applied_rules)

        cond do
          any_has_response_transformations?(applied_rules) ->
            fallback_for_response_transforms(parsed, state)

          true ->
            case classify_transformation(rule_request, transformed) do
              :no_wire_change ->
                # Engine reported `:transformed` but the only differences are
                # bookkeeping fields the engine annotates (e.g.
                # `:record_execution`, `:rule_evaluation_mode`,
                # `:rule_evaluation_time_us`) — no method / path / URL / body
                # / header bytes changed. The wire form is identical to the
                # original; stay on the streaming path.
                forward_unchanged(parsed, state)

              {:header_only_add, added_headers} ->
                # FR-014 narrow exception: pure header-add rules can stay on
                # the streaming path. The original request bytes are
                # preserved verbatim (case + order) and the added header
                # lines are appended before the head terminator. Body bytes
                # still flow untouched. Anything beyond `add` (remove,
                # replace, body mutation, method/path/URL change) still
                # falls back so byte fidelity is preserved for the unchanged
                # tail of the request.
                new_raw_headers = append_headers_to_raw(parsed.raw_headers, added_headers)
                forward_unchanged(%{parsed | raw_headers: new_raw_headers}, state)

              :other ->
                # FR-014: non-add mutations invalidate byte fidelity. Hand
                # the inbound socket back to the parse-reserialize handler
                # with the raw request bytes (head + already-buffered body
                # bytes) re-prepended.
                _ = release_inspection_buffer(Map.get(state, :preloaded_inspection))
                raw_bytes = build_fallback_raw_bytes(parsed, state)
                {:fallback, raw_bytes}
            end
        end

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

  # When a matched rule carries response-side transformations, the
  # streaming-stay path can't satisfy them — `relay_response/5` forwards
  # the upstream head verbatim to the inbound socket with no hook to add
  # / remove / rewrite response headers. Hand off the raw request bytes
  # to the parse-reserialize handler, which threads
  # `RoutingRuleEngine.apply_response_transformations/3` into its
  # response build path. Byte fidelity is already broken once the rule
  # mutates the response wire form by the operator's choice.
  defp fallback_for_response_transforms(parsed, state) do
    _ = release_inspection_buffer(Map.get(state, :preloaded_inspection))
    raw_bytes = build_fallback_raw_bytes(parsed, state)
    {:fallback, raw_bytes}
  end

  defp any_has_response_transformations?(rules) when is_list(rules) do
    Enum.any?(rules, &rule_has_response_transformations?/1)
  end

  defp any_has_response_transformations?(_), do: false

  defp rule_has_response_transformations?(rule) do
    case Map.get(rule, :response_transformations) do
      nil -> false
      [] -> false
      %{} = m when map_size(m) == 0 -> false
      _ -> true
    end
  end

  # Per-proxy-user rule_version override is stored on auth_info by
  # ProxyUserAuthenticator. Without forwarding it, all BFF traffic
  # collapses onto whichever evaluator mode the tenant has active
  # (typically `:compiled`) and ProxyUserRuleVersionTest fails because
  # rule_version=0 (force interpreted) and rule_version=N (pin to vN)
  # both have no effect.
  defp rule_engine_opts(state) do
    case get_in(state.auth_info || %{}, [:rule_version]) do
      nil -> []
      v -> [rule_version_override: v]
    end
  end

  # Stash rule-engine bookkeeping on state so `do_record` can populate
  # `rule_evaluation_mode`, `rules_applied`, etc. on the recorded
  # exchange. Without this, the streaming-stay paths (no_wire_change /
  # header_only_add / unchanged) record exchanges with nil mode and
  # rules_applied=false even though the engine ran.
  defp stash_rule_meta(state, tracked, applied_rules) do
    Map.put(state, :rule_meta, %{
      routing_rules_applied: applied_rules != [],
      matching_rules: applied_rules,
      compiled_rules_version: Map.get(tracked, :compiled_rules_version),
      rule_evaluation_time_us: Map.get(tracked, :rule_evaluation_time_us),
      rule_evaluation_mode: Map.get(tracked, :rule_evaluation_mode),
      record_execution: Map.get(tracked, :record_execution, false)
    })
  end

  # Classify a rule-engine transformation. Returns `{:header_only_add,
  # added}` when the only mutation is one or more new request headers
  # appearing on `transformed.headers` that weren't on the original
  # `rule_request.headers`. Anything else — value rewrites, deletions,
  # method/path/URL/body changes — returns `:other` so the caller falls
  # back to parse-reserialize.
  #
  # `added` is a list of `{name, value}` tuples in the order they appear
  # in the transformed map (sort order is not strictly defined for maps,
  # but consumers don't care — the wire receives one line per added pair
  # before the head terminator).
  defp classify_transformation(original, transformed) do
    cond do
      Map.get(original, :method) != Map.get(transformed, :method) -> :other
      Map.get(original, :path) != Map.get(transformed, :path) -> :other
      Map.get(original, :url) != Map.get(transformed, :url) -> :other
      Map.get(original, :body) != Map.get(transformed, :body) -> :other
      true -> classify_header_change(original, transformed)
    end
  end

  defp classify_header_change(original, transformed) do
    orig_headers = Map.get(original, :headers, %{})
    new_headers = Map.get(transformed, :headers, %{})

    same_existing? =
      Enum.all?(orig_headers, fn {k, v} -> Map.get(new_headers, k) == v end)

    added =
      for {k, v} <- new_headers,
          not Map.has_key?(orig_headers, k),
          do: {k, v}

    cond do
      not same_existing? -> :other
      added == [] -> :no_wire_change
      true -> {:header_only_add, added}
    end
  end

  # Append `added` header lines to `raw_headers`, preserving the original
  # bytes (case + order) and inserting the new lines just before the
  # head's terminating `\r\n\r\n`. RFC 7230 §3.2 makes header order
  # immaterial for semantics, so the new lines land at the end of the
  # block — natural for `add`-style rules.
  defp append_headers_to_raw(raw_headers, added) do
    added_block =
      added
      |> Enum.map(fn {name, value} -> [name, ": ", value, "\r\n"] end)
      |> IO.iodata_to_binary()

    case String.split(raw_headers, "\r\n\r\n", parts: 2) do
      [head, _trailing] -> head <> "\r\n" <> added_block <> "\r\n"
      _ -> raw_headers <> added_block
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
          {:ok, response, phases, state} ->
            response_time_us = System.monotonic_time(:microsecond) - started_us

            emit_request_stop(
              parsed,
              response,
              response_time_us,
              Map.put(phases, :ensure_upstream_us, ensure_upstream_us)
            )

            safe_record(parsed, response, %{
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

          {:upgraded, response, phases, state} ->
            # WebSocket upgrade is terminal: the relay has closed both
            # sockets, recording records the 101 handshake exchange,
            # and we return `:ok` so the caller does NOT iterate `loop/1`.
            # The state's `upstream` is no longer valid; clear it from
            # the process dict so any caller-side cleanup is a no-op.
            response_time_us = System.monotonic_time(:microsecond) - started_us

            emit_request_stop(
              parsed,
              response,
              response_time_us,
              Map.put(phases, :ensure_upstream_us, ensure_upstream_us)
            )

            safe_record(parsed, response, %{
              state: state,
              requested_at: requested_at,
              response_time_us: response_time_us
            })

            safe_record_ws_session(parsed, response, state)
            emit_ws_relay_stop(state, Map.get(response, :ws_summary, %{}))

            Process.put(:byte_faithful_upstream, nil)
            :ok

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
              safe_record_failure(parsed, state, requested_at, started_us, reason, 502)
              {:error, reason}
            end

          {:error, reason} ->
            emit_request_error(parsed, :request_failed, reason, started_us)
            Logger.warning("ByteFaithfulForward: request error: #{inspect(reason)}")
            safe_record_failure(parsed, state, requested_at, started_us, reason, 502)
            handle_upstream_error(parsed, state, 502, reason)
        end

      {:error, reason} ->
        emit_request_error(parsed, :upstream_connect_failed, reason, started_us)
        Logger.warning("ByteFaithfulForward: upstream connect failed: #{inspect(reason)}")
        safe_record_failure(parsed, state, requested_at, started_us, reason, 502)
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

        # Initialize the request and response body tees once we know the
        # request URL. Both tees share the same on_overflow strategy
        # (computed from URL host + tenant's save_large_payload_to_file_domains),
        # different content-type defaults so the on-disk file extension is
        # correct if we spill.
        request_tee = init_body_tee(parsed, state, default_content_type(parsed))
        response_tee = init_body_tee(parsed, state, "application/octet-stream")

        # When the body was pre-buffered (Phase B path), send it directly
        # to upstream from the captured bytes and skip the streaming read
        # loop — inbound has already been drained for this request.
        # `:preloaded_body` is the under-cap full body; `:preloaded_prefix`
        # is the over-cap captured prefix that needs prefix-then-stream.
        # The inspection buffer travels on `state.preloaded_inspection`
        # and is finalized below. Otherwise, allocate a per-request
        # inspection buffer here (Phase A streaming path).
        body_result =
          cond do
            Map.get(state, :preloaded_body) != nil ->
              send_preloaded_body(
                state.upstream,
                Map.get(state, :preloaded_body),
                request_tee,
                Map.get(state, :preloaded_leftover, <<>>),
                Map.get(state, :preloaded_inspection)
              )

            Map.get(state, :preloaded_prefix) != nil ->
              send_prefix_then_stream(state, request_tee)

            true ->
              inspection_buffer = maybe_allocate_inspection_buffer(parsed, state)

              stream_body(
                state.inbound,
                state.upstream,
                framing,
                request_tee,
                initial_body,
                inspection_buffer
              )
          end

        case body_result do
          {:ok, request_tee_after, leftover, inspection_buffer_after} ->
            state =
              state
              |> Map.put(:pipeline_buffer, leftover)
              |> Map.put(:preloaded_body, nil)
              |> Map.put(:preloaded_prefix, nil)
              |> Map.put(:preloaded_resume, nil)
              |> Map.put(:preloaded_leftover, nil)
              |> Map.put(:preloaded_inspection, nil)

            t_after_body = System.monotonic_time(:microsecond)

            # Fire `:buffered` (or `:skipped`) telemetry. Phase A: the
            # decoded view is discarded immediately; matcher re-evaluation
            # against the buffered body runs in `handle_request_with_body`
            # (Phase B). Either way, telemetry fires once per request.
            _ = finalize_inspection_buffer(inspection_buffer_after)

            case relay_response(state.upstream, state.inbound, parsed, state, response_tee) do
              {:ok, response} ->
                t_after_relay = System.monotonic_time(:microsecond)

                phases = %{
                  send_head_us: t_after_head - t_start,
                  send_body_us: t_after_body - t_after_head,
                  relay_response_us: t_after_relay - t_after_body
                }

                response = Map.put(response, :request_body_tee, request_tee_after)
                {:ok, response, phases, state}

              {:upgraded, response} ->
                # WebSocket upgrade — relay has owned and closed both
                # sockets. The connection is terminal (FR-019h). Caller
                # MUST NOT loop and MUST NOT reuse `state.upstream`.
                t_after_relay = System.monotonic_time(:microsecond)

                phases = %{
                  send_head_us: t_after_head - t_start,
                  send_body_us: t_after_body - t_after_head,
                  relay_response_us: t_after_relay - t_after_body
                }

                response = Map.put(response, :request_body_tee, request_tee_after)
                {:upgraded, response, phases, state}

              {:error, reason} when reason in [:closed, :timeout, :etimedout] ->
                # Upstream half-closed after we sent the head but before it
                # produced a response. Safe to retry on a fresh upstream
                # IFF the request had no body — otherwise the inbound body
                # bytes have already been consumed and cannot be replayed.
                BodyTee.discard(request_tee_after)
                BodyTee.discard(response_tee)

                if framing == :no_body do
                  {:retry_with_fresh_upstream, {:relay_response, reason}}
                else
                  {:error, {:relay_response, reason}}
                end

              {:error, reason} ->
                BodyTee.discard(request_tee_after)
                BodyTee.discard(response_tee)
                {:error, {:relay_response, reason}}
            end

          {:error, reason} ->
            BodyTee.discard(request_tee)
            BodyTee.discard(response_tee)
            _ = release_inspection_buffer(Map.get(state, :preloaded_inspection))
            {:error, {:stream_body, reason}}
        end
    end
  end

  # Send a pre-buffered request body to upstream in one shot, feeding the
  # captured bytes into the request tee for byte-faithful recording. The
  # inspection buffer was already filled during pre-buffer; we just hand
  # it back to the caller for finalization.
  defp send_preloaded_body(upstream, body, request_tee, leftover, ib) do
    case do_send(upstream, body) do
      :ok ->
        tee_after = ReactiveProxy.Proxy.BodyTee.capture(request_tee, body)
        {:ok, tee_after, leftover, ib}

      {:error, reason} ->
        {:error, {:upstream_send_failed, reason}}
    end
  end

  # Phase B over-cap: the captured prefix has been recorded byte-faithfully
  # but the body is too large to inspect fully. Send the prefix to upstream,
  # then continue streaming the rest from inbound with the resume framing.
  # The inspection buffer is in `:over_cap` state; further `feed/2` calls
  # are no-ops, but threading it through keeps `wire_size` accurate for
  # telemetry's eventual `:skipped` event.
  defp send_prefix_then_stream(state, request_tee) do
    prefix = Map.get(state, :preloaded_prefix)
    leftover_init = Map.get(state, :preloaded_leftover, <<>>)
    ib = Map.get(state, :preloaded_inspection)
    resume = Map.get(state, :preloaded_resume)

    case do_send(state.upstream, prefix) do
      :ok ->
        tee_after_prefix = ReactiveProxy.Proxy.BodyTee.capture(request_tee, prefix)

        opts = [initial_data: leftover_init, inspection_buffer: ib]

        case Http1BodyTee.stream(
               state.inbound,
               state.upstream,
               resume,
               {:body_tee, tee_after_prefix},
               opts
             ) do
          {:ok, {:body_tee, tee_after}, leftover, ib_after} ->
            {:ok, tee_after, leftover, ib_after}

          # `:no_body` resume can't actually happen here (resume is
          # always {:length, _} or :chunked) but cover the shape for
          # completeness.
          {:ok, nil, leftover, ib_after} ->
            {:ok, tee_after_prefix, leftover, ib_after}

          {:error, _} = err ->
            err
        end

      {:error, reason} ->
        {:error, {:upstream_send_failed, reason}}
    end
  end

  defp stream_body(inbound, upstream, framing, request_tee, initial_data, inspection_buffer) do
    opts = [initial_data: initial_data, inspection_buffer: inspection_buffer]

    case Http1BodyTee.stream(inbound, upstream, framing, {:body_tee, request_tee}, opts) do
      {:ok, {:body_tee, tee_after}, leftover, ib_after} ->
        {:ok, tee_after, leftover, ib_after}

      # `:no_body` framing returns `nil` — pass the (untouched) tee back.
      {:ok, nil, leftover, ib_after} ->
        {:ok, request_tee, leftover, ib_after}

      {:error, _} = err ->
        err
    end
  end

  # Allocate an InspectionBuffer for this request iff the streaming
  # decision says to. Reads `Content-Encoding` from the parsed raw headers
  # and hands it to `Forwarder.maybe_allocate_buffer/3`. Returns `nil` when
  # no decision is in scope (e.g. caller bypassed Forwarder) or when the
  # decision is `inspection_buffer: :skip`.
  defp maybe_allocate_inspection_buffer(parsed, state) do
    decision = streaming_decision(state)
    encoding = request_content_encoding(parsed)
    StreamingForwarder.maybe_allocate_buffer(decision, encoding, tenant_id: state.tenant_id)
  end

  defp streaming_decision(state) do
    case Keyword.get(state.opts, :streaming_decision) do
      %{} = d -> d
      _ -> %{inspection_buffer: :skip}
    end
  end

  # Phase B: pre-buffer the request body from inbound BEFORE TestExecutor
  # runs, so body matchers see the actual bytes and a mock match can
  # short-circuit upstream contact.
  #
  # Eligibility:
  #
  #   * Streaming decision says `inspection_buffer: :allocate`.
  #   * Body framing is `{:length, _}` or `:chunked`.
  #
  # `:no_body` falls through to the streaming-during-forward path.
  # `pre_buffer/4` decides full vs over-cap: length under-cap fits in
  # one shot; length over-cap captures `cap` bytes; chunked reads
  # chunks until the inspection buffer's `:over_cap` transition.
  #
  # Returns:
  #
  #   * `{:pre_buffered, body, matcher_body, leftover, ib, state}` —
  #     under-cap. body is the byte-faithful captured body; matcher_body
  #     is the decoded view appropriate for matcher input (raw bytes
  #     for length-framed identity, `peek_decoded(ib)` for chunked).
  #   * `{:cap_exceeded, prefix, leftover, ib, resume, state}` — body
  #     exceeded the cap. `prefix` is the byte-faithful captured prefix;
  #     `resume` is `{:length, remaining}` or `:chunked`. The forward
  #     path sends `prefix` to upstream then streams the rest with
  #     `framing = resume` and `initial_data = leftover`.
  #   * `{:no_pre_buffer, state}` — not eligible, or pre-buffering
  #     failed before consuming any bytes (`pipeline_buffer` restored).
  defp maybe_pre_buffer_body(parsed, state) do
    decision = streaming_decision(state)
    framing = Http1RequestParser.body_framing(parsed)

    cond do
      Map.get(decision, :inspection_buffer) != :allocate ->
        {:no_pre_buffer, state}

      framing == :no_body ->
        {:no_pre_buffer, state}

      true ->
        cap = Map.get(decision, :inspection_cap_bytes) || 1_048_576

        case framing do
          {:length, _n} -> do_pre_buffer_body(parsed, state, framing, cap)
          :chunked -> do_pre_buffer_body(parsed, state, :chunked, cap)
          _ -> {:no_pre_buffer, state}
        end
    end
  end

  defp do_pre_buffer_body(parsed, state, framing, cap) do
    ib = maybe_allocate_inspection_buffer(parsed, state)
    initial = state.pipeline_buffer
    state = %{state | pipeline_buffer: <<>>}

    opts = [initial_data: initial, inspection_buffer: ib]

    case Http1BodyTee.pre_buffer(state.inbound, framing, cap, opts) do
      {:full, body, leftover, ib_after} ->
        matcher_body = compute_matcher_body(framing, body, ib_after)
        {:pre_buffered, body, matcher_body, leftover, ib_after, state}

      {:over_cap, prefix, leftover, ib_after, resume} ->
        {:cap_exceeded, prefix, leftover, ib_after, resume, state}

      {:error, _reason} ->
        _ = release_inspection_buffer(ib)
        # Restore the prefix so the existing path can attempt the read
        # without losing any already-arrived body bytes.
        {:no_pre_buffer, %{state | pipeline_buffer: initial}}
    end
  end

  # Construct raw bytes for legacy parse-reserialize fallback. Includes
  # any Phase-B preloaded body bytes (full body for under-cap, captured
  # prefix for over-cap) plus the leftover, so the legacy handler sees
  # an intact body. For non-pre-buffered requests this collapses to the
  # original behavior: head + pipeline_buffer.
  defp build_fallback_raw_bytes(parsed, state) do
    preloaded =
      cond do
        Map.get(state, :preloaded_body) != nil -> Map.get(state, :preloaded_body)
        Map.get(state, :preloaded_prefix) != nil -> Map.get(state, :preloaded_prefix)
        true -> <<>>
      end

    leftover = Map.get(state, :preloaded_leftover) || <<>>

    parsed.raw_request_line <>
      parsed.raw_headers <>
      state.pipeline_buffer <>
      preloaded <>
      leftover
  end

  # Length-framed identity bodies: matcher input = raw bytes (current
  # behavior). Chunked: matcher input = decoded view from the inspection
  # buffer (the byte-faithful body carries chunk framing matchers can't
  # parse). Compressed length-framed bodies still pass raw bytes today
  # — `peek_decoded` would be the soft-fix but is out of scope for now.
  defp compute_matcher_body(:chunked, _body, ib) do
    case InspectionBuffer.peek_decoded(ib) do
      {:ok, decoded} -> decoded
      {:skip, _} -> <<>>
    end
  end

  defp compute_matcher_body({:length, _}, body, _ib), do: body

  defp finalize_preloaded_inspection(state) do
    case Map.get(state, :preloaded_inspection) do
      nil ->
        state

      ib ->
        _ = finalize_inspection_buffer(ib)
        Map.put(state, :preloaded_inspection, nil)
    end
  end

  defp restore_pipeline_from_preload(state) do
    case Map.get(state, :preloaded_leftover) do
      nil ->
        state

      leftover ->
        state
        |> Map.put(:pipeline_buffer, leftover)
        |> Map.put(:preloaded_body, nil)
        |> Map.put(:preloaded_prefix, nil)
        |> Map.put(:preloaded_resume, nil)
        |> Map.put(:preloaded_leftover, nil)
    end
  end

  defp finalize_inspection_buffer(nil), do: :ok

  defp finalize_inspection_buffer(buf) do
    # Phase A: the decoded view is fired through telemetry but not consumed
    # by the matcher engine yet (Phase B). Ignore the return.
    _ = InspectionBuffer.complete(buf)
    :ok
  end

  defp release_inspection_buffer(nil), do: :ok
  defp release_inspection_buffer(buf), do: InspectionBuffer.release(buf)

  defp request_content_encoding(parsed) do
    headers = parse_raw_request_headers(parsed.raw_headers)

    value =
      Enum.find_value(headers, fn {k, v} ->
        if String.downcase(k) == "content-encoding", do: v
      end)

    parse_content_encoding(value)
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

  defp init_body_tee(parsed, state, default_content_type) do
    url = build_request_url(parsed, parsed.path)

    on_overflow =
      if state.tenant_id,
        do: BodyStorage.overflow_strategy_for(url, state.tenant_id),
        else: :truncate

    BodyTee.init(
      on_overflow: on_overflow,
      threshold: BodyStorage.inline_threshold(),
      tenant_id: state.tenant_id,
      record_id: Uniq.UUID.uuid7(),
      url: url,
      content_type: default_content_type
    )
  end

  defp default_content_type(parsed) do
    case parse_raw_request_headers(parsed.raw_headers) do
      headers when is_list(headers) ->
        Enum.find_value(headers, "application/octet-stream", fn {k, v} ->
          if String.downcase(k) == "content-type", do: v
        end)

      _ ->
        "application/octet-stream"
    end
  end

  defp drop_upstream(state) do
    maybe_record_outbound_close(:dropped)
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

  defp relay_response(upstream, inbound, parsed, state, response_tee) do
    t0 = System.monotonic_time(:microsecond)

    case read_response_head(upstream, <<>>) do
      {:ok, head_bytes, :upgrade, status, headers_map, body_carryover} ->
        # `body_carryover` here is anything the upstream sent on the same
        # recv as the 101 head — typically empty, but possible if the
        # upstream coalesced. Push the head verbatim into the inbound,
        # then transfer ownership of both sockets to the WebSocket relay.
        # The relay closes both sockets when done.
        t_after_head_read = System.monotonic_time(:microsecond)

        with :ok <- do_send(inbound, head_bytes) do
          t_after_head_send = System.monotonic_time(:microsecond)

          relay_opts = build_relay_recorders(parsed, state, headers_map)

          # Whatever bundled body bytes the upstream sent with the 101
          # head — if any — must reach the inbound (already done by
          # the upstream-side recorder via the relay's u2c feed), so
          # push them to the inbound socket too, in order, before
          # active mode takes over.
          _ =
            if body_carryover != <<>> do
              do_send(inbound, body_carryover)
            else
              :ok
            end

          relay_result =
            ReactiveProxy.Proxy.Streaming.WebSocketRelay.relay(inbound, upstream, relay_opts)

          case relay_result do
            {:ok, ws_summary} ->
              t_end = System.monotonic_time(:microsecond)

              phases = %{
                upstream_head_us: t_after_head_read - t0,
                send_head_to_client_us: t_after_head_send - t_after_head_read,
                body_copy_us: t_end - t_after_head_send
              }

              {:upgraded,
               %{
                 status: status,
                 headers: headers_map,
                 body: <<>>,
                 upstream_keep_alive?: false,
                 relay_phases: phases,
                 ws_summary: ws_summary,
                 ws_session_id: Keyword.get(relay_opts, :session_id)
               }}

            {:error, _} = err ->
              err
          end
        end

      {:ok, head_bytes, framing, status, headers_map, body_carryover} ->
        t_after_head_read = System.monotonic_time(:microsecond)

        with :ok <- do_send(inbound, head_bytes) do
          t_after_head_send = System.monotonic_time(:microsecond)
          captured0 = BodyTee.capture(response_tee, body_carryover)

          result =
            case framing do
              :no_body ->
                {:ok, captured0}

              {:length, n} ->
                copy_bytes(upstream, inbound, n, captured0)

              :chunked ->
                # Seed copy_chunked's tail-window with the bytes that came
                # in the same recv as the response head. For small responses
                # the entire chunked body + terminator can arrive in `rest`,
                # in which case we MUST recognize the `0\r\n\r\n` terminator
                # already in hand — otherwise copy_chunked recvs forever and
                # we wait for the upstream's idle timeout (15s+) before
                # surfacing a spurious 502.
                initial_tail = binary_tail(body_carryover, 5)

                if initial_tail == "0\r\n\r\n" do
                  {:ok, captured0}
                else
                  copy_chunked(upstream, inbound, initial_tail, captured0)
                end

              :until_close ->
                copy_until_close(upstream, inbound, captured0)
            end

          case result do
            {:ok, body_tee_after} ->
              if status == 100 do
                # 100 Continue is informational; the real response follows.
                # Discard the (likely empty) tee from the 100 and start fresh
                # for the real response, since the tee carries an FD if it
                # spilled — though for an interim 100 with empty body it
                # won't have spilled.
                BodyTee.discard(body_tee_after)
                fresh_tee = init_body_tee(parsed, state, "application/octet-stream")
                relay_response(upstream, inbound, parsed, state, fresh_tee)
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
                   body: <<>>,
                   body_tee: body_tee_after,
                   upstream_keep_alive?: upstream_keep_alive?,
                   relay_phases: phases
                 }}
              end

            err ->
              BodyTee.discard(response_tee)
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

    # Preserve original-case header names for the recording (FR-002 +
    # the entire reason byte-faithful exists). Lowercased forms are
    # only used for case-insensitive lookup of framing-control headers
    # below; the recorded map keeps the case the upstream sent.
    pairs =
      Enum.map(header_lines, fn line ->
        case String.split(line, ":", parts: 2) do
          [k, v] -> {String.trim(k), String.trim(v)}
          _ -> {"", ""}
        end
      end)

    framing =
      cond do
        # 101 Switching Protocols is terminal: after the head + headers
        # are forwarded, the connection is no longer HTTP — it switches
        # to whatever protocol the Upgrade header named (typically
        # WebSocket). Surface this distinct from `:no_body` so
        # `relay_response/2` can hand the sockets to the WebSocket relay
        # instead of looping back for the next HTTP request (FR-019g/h).
        status == 101 -> :upgrade
        status in [204, 304] or div(status, 100) == 1 -> :no_body
        chunked_response?(pairs) -> :chunked
        cl = content_length(pairs) -> {:length, cl}
        true -> :until_close
      end

    {framing, status, headers_pairs_to_map(pairs)}
  end

  # Build a map for the recorder. Header names keep the case the upstream
  # sent. Duplicates with names that match case-insensitively (RFC 7230
  # §3.2 — header names are case-insensitive for matching but case
  # SHOULD be preserved as transmitted) are joined into a single slot
  # under the FIRST-seen case, with values combined per RFC 7230 §3.2.2.
  # Set-Cookie is kept as a list because cookie attributes may
  # legitimately contain commas
  # (`HttpExchangeRecorder.normalize_response_headers` follows the same
  # convention).
  defp headers_pairs_to_map(pairs) do
    {map, _index} =
      Enum.reduce(pairs, {%{}, %{}}, fn
        {"", _}, acc ->
          acc

        {k, v}, {map, index} ->
          lower = String.downcase(k)

          cond do
            lower == "set-cookie" ->
              # Use the first-seen case as the slot key, accumulate into
              # a list so each cookie stays a separate header.
              case Map.get(index, lower) do
                nil ->
                  {Map.put(map, k, [v]), Map.put(index, lower, k)}

                existing_key ->
                  {Map.update!(map, existing_key, fn
                     list when is_list(list) -> list ++ [v]
                     other -> [other, v]
                   end), index}
              end

            true ->
              case Map.get(index, lower) do
                nil ->
                  {Map.put(map, k, v), Map.put(index, lower, k)}

                existing_key ->
                  {Map.update!(map, existing_key, fn old -> old <> ", " <> v end), index}
              end
          end
      end)

    map
  end

  defp chunked_response?(headers) do
    Enum.any?(headers, fn {k, v} ->
      String.downcase(k) == "transfer-encoding" and
        String.contains?(String.downcase(v), "chunked")
    end)
  end

  defp content_length(headers) do
    case Enum.find(headers, fn {k, _} -> String.downcase(k) == "content-length" end) do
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
            copy_bytes(from, to, n - byte_size(bytes), BodyTee.capture(captured, bytes))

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
            captured = BodyTee.capture(captured, bytes)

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
          :ok -> copy_until_close(from, to, BodyTee.capture(captured, bytes))
          err -> err
        end

      {:error, :closed} ->
        {:ok, captured}

      err ->
        err
    end
  end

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
        do_open_upstream(state, host, port, parsed)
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

  defp do_open_upstream(state, host, port, parsed \\ nil) do
    # Upstream transport priority:
    #   1. Absolute-URI request line carries an authoritative scheme
    #      (`GET https://h/p HTTP/1.1` → TLS upstream regardless of how
    #      the client connected to the proxy).
    #   2. Otherwise mirror inbound transport: TLS inbound (CONNECT-MITM)
    #      → TLS upstream; plaintext inbound → plaintext upstream
    #      (FR-019b).
    case absolute_uri_scheme(parsed) || transport(state.inbound) do
      :tls -> do_open_upstream_tls(state, host, port)
      :https -> do_open_upstream_tls(state, host, port)
      _ -> do_open_upstream_tcp(state, host, port)
    end
  end

  defp absolute_uri_scheme(%{request_target_scheme: :https}), do: :https
  defp absolute_uri_scheme(%{request_target_scheme: :http}), do: :http
  defp absolute_uri_scheme(_), do: nil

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
        Process.put(:byte_faithful_outbound_tenant_id, state.tenant_id)
        record_outbound_open_for_bff(socket, :tcp, host, port, state.tenant_id)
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
        Process.put(:byte_faithful_outbound_tenant_id, state.tenant_id)
        record_outbound_open_for_bff(socket, :tls, host, port, state.tenant_id)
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

  defp safe_record(parsed, response, ctx) do
    try do
      do_record(parsed, response, ctx)
    rescue
      e ->
        Logger.error(
          "ByteFaithfulForward: failed to record exchange: #{inspect(e)}\n" <>
            Exception.format_stacktrace(__STACKTRACE__)
        )
    end
  end

  # Recording parity for upstream-side failures (connect failed, stream-body
  # failed, relay-response timeout, etc.) on the streaming/byte-faithful
  # path. Without this the proxy sends a 502 to the client but no
  # `http_exchanges` row is written — the monitor shows nothing while the
  # client gets an opaque "Bad Gateway". The request tees have already been
  # discarded by the error producers (e.g. `relay_response` at the call site
  # discards both `request_tee_after` and `response_tee`), so the body
  # columns will be empty; URL, method, headers, status, timestamp, and
  # tenant linkage are preserved.
  defp safe_record_failure(parsed, state, requested_at, started_us, reason, status) do
    try do
      response_time_us = System.monotonic_time(:microsecond) - started_us

      # Headers must be a map — `downcase_keys/1` in `do_record` expects a
      # map, and ExchangeBuffer's Postgres insert serializes via Jason which
      # cannot encode bare tuples.
      response = %{
        status: status,
        headers: %{"content-type" => "text/plain", "content-length" => "11"},
        body: "Bad Gateway",
        request_body_tee: nil,
        body_tee: nil,
        upstream_keep_alive?: false,
        upstream_failure_reason: reason
      }

      do_record(parsed, response, %{
        state: state,
        requested_at: requested_at,
        response_time_us: response_time_us
      })
    rescue
      e ->
        Logger.error(
          "ByteFaithfulForward: failed to record failure exchange: #{inspect(e)}\n" <>
            Exception.format_stacktrace(__STACKTRACE__)
        )
    end
  end

  defp do_record(parsed, response, ctx) do
    %{state: state, requested_at: requested_at, response_time_us: response_time_us} = ctx
    {path, query_params} = split_path_and_query(parsed.path)
    request_headers_map = headers_list_to_map(parse_raw_request_headers(parsed.raw_headers))
    response_headers_map = downcase_keys(response.headers)

    # Finalize both BodyTees and shape into the recorder's input. Inline
    # results pass through `body` + `original_body_size`; truncated and
    # file-spilled results carry a complete `BodyStorage.storage_result()`
    # via `body_storage`, which the recorder treats as authoritative.
    # Compressed bodies and tenants with redaction enabled need to round-
    # trip through the recorder's decompress + redact pipeline, so we
    # un-bake `body_storage` in those cases (see
    # `Streaming.Recording.realize_body_if_needed/3` for the matching
    # logic on the streaming substrate).
    {request_body, request_original_size, request_body_storage, _} =
      BodyTee.to_recording_result(Map.get(response, :request_body_tee), request_headers_map)
      |> realize_body_if_needed(request_headers_map, state.tenant_id)

    {response_body, _response_original_size, response_body_storage, _} =
      BodyTee.to_recording_result(Map.get(response, :body_tee), response_headers_map)
      |> realize_body_if_needed(response_headers_map, state.tenant_id)

    rule_meta = Map.get(state, :rule_meta, %{})

    prepared_request =
      %{
        # MUST be UUIDv7 — `http_exchanges` is range-partitioned by `id` with
        # bounds derived from UUIDv7 timestamps. Random UUIDv4 ids fall into
        # the per-tenant `_default` partition that the LiveView queries don't
        # read, making byte-faithful traffic invisible after refresh.
        record_id: Uniq.UUID.uuid7(),
        method: parsed.method |> Atom.to_string() |> String.upcase(),
        url: build_request_url(parsed, path),
        headers: request_headers_map,
        query_params: query_params,
        body: request_body,
        client_ip: state.client_ip,
        user_agent: Map.get(request_headers_map, "user-agent"),
        requested_at: requested_at,
        user_id: Map.get(state.auth_info, :proxy_user_id),
        proxy_user_id: Map.get(state.auth_info, :proxy_user_id),
        tenant_id: state.tenant_id,
        auth_method: Map.get(state.auth_info, :method),
        auth_ip: state.client_ip,
        client_protocol: format_http_version(parsed.http_version),
        forwarding_mode: Keyword.get(state.opts, :forwarding_mode, :byte_faithful),
        # Rule-engine bookkeeping threaded from `apply_rules_and_dispatch`.
        # `stash_rule_meta/3` captures these from the engine's tracked
        # request — without this, streaming-stay branches (no_wire_change,
        # header_only_add, unchanged) record exchanges with nil mode and
        # rules_applied=false even though the engine ran.
        routing_rules_applied: Map.get(rule_meta, :routing_rules_applied, false),
        matching_rules: Map.get(rule_meta, :matching_rules, []),
        compiled_rules_version: Map.get(rule_meta, :compiled_rules_version),
        rule_evaluation_time_us: Map.get(rule_meta, :rule_evaluation_time_us),
        rule_evaluation_mode: Map.get(rule_meta, :rule_evaluation_mode),
        record_execution: Map.get(rule_meta, :record_execution, false),
        original_body_size: request_original_size,
        # Plumbed through `maybe_dispatch_byte_faithful_ssl/7` (HTTPS) and the
        # plain-TCP dispatcher when present on the auth_info. The
        # `connection_recording_h2_test` HTTPS-CONNECT case asserts this is set.
        inbound_connection_id: Map.get(state.auth_info, :inbound_connection_id),
        request_trailing_headers: []
      }
      |> maybe_put_body_storage(request_body_storage)

    response_struct =
      %ReactiveProxy.Proxy.Response{
        status: response.status,
        headers: response.headers,
        body: response_body,
        trailers: [],
        private: upstream_tls_private(state)
      }
      |> maybe_put_response_body_storage(response_body_storage)

    HttpExchangeRecorder.record_exchange_async(
      prepared_request,
      response_struct,
      response_time_us
    )
  end

  defp maybe_put_body_storage(map, nil), do: map
  defp maybe_put_body_storage(map, {:ok, _} = storage), do: Map.put(map, :body_storage, storage)

  defp maybe_put_response_body_storage(response, nil), do: response

  defp maybe_put_response_body_storage(response, {:ok, _} = storage),
    do: Map.put(response, :body_storage, storage)

  # Mirror of `Streaming.Recording.realize_body_if_needed/3`. See that
  # function for the rationale — short version: a pre-baked `body_storage`
  # short-circuits the recorder's decompress + redact pipeline, which is
  # only safe when the body has neither.
  defp realize_body_if_needed({body, original_size, nil, ct}, _headers, _tenant_id),
    do: {body, original_size, nil, ct}

  defp realize_body_if_needed({body, original_size, {:ok, storage} = bs, ct}, headers, tenant_id) do
    if needs_recorder_pipeline?(storage, headers, tenant_id) do
      content = read_body_storage(storage)
      drop_staging_file(storage)
      {content, original_size, nil, ct}
    else
      {body, original_size, bs, ct}
    end
  end

  defp realize_body_if_needed(passthrough, _headers, _tenant_id), do: passthrough

  defp needs_recorder_pipeline?(%{content_encoding: ce}, _headers, _tenant_id)
       when is_binary(ce) and ce in ["gzip", "x-gzip", "deflate", "br", "zstd"],
       do: true

  defp needs_recorder_pipeline?(_storage, _headers, tenant_id) do
    body_redaction_active?(tenant_id)
  end

  # A tenant with redaction enabled but no body patterns applies
  # redaction only to headers / query params; pulling bodies back from
  # staging just to run a no-op `redact_body/2` would lose the
  # original-size accounting on truncated-inline shapes.
  defp body_redaction_active?(tenant_id) do
    ReactiveProxy.DataRedactor.redaction_enabled?(tenant_id) and
      case ReactiveProxy.Settings.get_redact_body_patterns(tenant_id) do
        list when is_list(list) and list != [] -> true
        _ -> false
      end
  end

  defp read_body_storage(%{storage_type: :file, file_path: path}) when is_binary(path) do
    case File.read(path) do
      {:ok, content} -> content
      {:error, _} -> <<>>
    end
  end

  defp read_body_storage(%{content: content}) when is_binary(content), do: content
  defp read_body_storage(_), do: <<>>

  defp drop_staging_file(%{storage_type: :file, file_path: path}) when is_binary(path) do
    _ = File.rm(path)
    :ok
  end

  defp drop_staging_file(_), do: :ok

  defp downcase_keys(headers) when is_map(headers) do
    Map.new(headers, fn {k, v} -> {String.downcase(to_string(k)), v} end)
  end

  defp downcase_keys(_), do: %{}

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

  # Build the relay options for a WebSocket upgrade. Creates the
  # `WebSocketSession` row up-front so the per-frame recorders have a
  # session_id to attribute messages to. Detects per-message-deflate
  # from the response's `Sec-WebSocket-Extensions` header and sets up
  # per-direction inflate contexts on the recorders.
  defp build_relay_recorders(nil, _state, _response_headers), do: []
  defp build_relay_recorders(_parsed, nil, _response_headers), do: []

  defp build_relay_recorders(parsed, state, response_headers) do
    pmd? = response_pmd_negotiated?(response_headers)
    {upstream_host, upstream_port} = upstream_host_port(parsed)
    {path, query_params} = split_path_and_query(parsed.path)
    request_headers_map = headers_list_to_map(parse_raw_request_headers(parsed.raw_headers))

    session_id = Uniq.UUID.uuid7()

    attrs = %{
      session_id: session_id,
      tenant_id: state.tenant_id,
      client_ip: state.client_ip,
      client_port: 0,
      upstream_url: build_websocket_url(parsed, path, state),
      query_params: query_params,
      upstream_host: upstream_host,
      upstream_port: upstream_port,
      protocol: ws_protocol(state),
      headers: request_headers_map,
      metadata: %{
        forwarding_mode:
          state.opts |> Keyword.get(:forwarding_mode, :byte_faithful) |> Atom.to_string()
      },
      inbound_connection_id: Map.get(state.auth_info, :inbound_connection_id)
    }

    case WebSocketRecorder.record_session_buffered(attrs) do
      {:ok, _} ->
        WebSocketRecorder.record_connection(session_id, response_headers)

        c2u_recorder =
          ReactiveProxy.Proxy.ByteFaithfulWebSocketFrameRecorder.new(
            session_id,
            :client_to_server,
            pmd: pmd?
          )

        u2c_recorder =
          ReactiveProxy.Proxy.ByteFaithfulWebSocketFrameRecorder.new(
            session_id,
            :server_to_client,
            pmd: pmd?
          )

        [
          session_id: session_id,
          c2u_recorder: c2u_recorder,
          u2c_recorder: u2c_recorder
        ]

      err ->
        Logger.error(
          "ByteFaithfulForward: WebSocketRecorder.record_session_buffered failed: #{inspect(err)}"
        )

        []
    end
  rescue
    e ->
      Logger.error(
        "ByteFaithfulForward: build_relay_recorders failed: #{inspect(e)}\n" <>
          Exception.format_stacktrace(__STACKTRACE__)
      )

      []
  end

  defp response_pmd_negotiated?(headers_map) do
    case Map.get(headers_map, "sec-websocket-extensions") do
      nil -> false
      v when is_binary(v) -> String.contains?(String.downcase(v), "permessage-deflate")
      _ -> false
    end
  end

  # Record a WebSocketSession row + final byte counters for an upgrade
  # that came through the byte-faithful relay. Per FR-019k there are
  # NO websocket_message rows on this path — frames stay opaque to
  # the proxy.
  defp safe_record_ws_session(parsed, response, state) do
    try do
      do_record_ws_session(parsed, response, state)
    rescue
      e ->
        Logger.error(
          "ByteFaithfulForward: failed to record ws session: #{inspect(e)}\n" <>
            Exception.format_stacktrace(__STACKTRACE__)
        )
    end
  end

  defp do_record_ws_session(_parsed, response, _state) do
    ws_summary = Map.get(response, :ws_summary, %{})
    bytes_c2u = Map.get(ws_summary, :bytes_client_to_upstream, 0)
    bytes_u2c = Map.get(ws_summary, :bytes_upstream_to_client, 0)
    close_reason = Map.get(ws_summary, :close_reason, :half_close)

    case Map.get(response, :ws_session_id) do
      nil ->
        # `build_relay_recorders/3` failed to create the session row
        # (e.g. recorder unavailable). Nothing to update — log and
        # continue so forwarding stays healthy.
        Logger.warning(
          "ByteFaithfulForward: WS upgrade had no session_id; skipping stats/close update"
        )

      session_id when is_binary(session_id) ->
        WebSocketRecorder.update_stats(session_id, bytes_c2u, bytes_u2c)
        WebSocketRecorder.record_close(session_id, nil, Atom.to_string(close_reason))
    end

    :ok
  end

  defp ws_protocol(state) do
    case transport(state.inbound) do
      :tls -> "wss"
      _ -> "ws"
    end
  end

  # Build a `ws://` or `wss://` URL for the WebSocket session row,
  # matching the parse-reserialize convention in
  # `http_proxy_server.ex:build_websocket_url/2`. The byte-faithful
  # `http_exchange` row for the 101 still records `http://` / `https://`
  # (it's an HTTP/1.1 upgrade exchange in that schema), but
  # `WebSocketSession.upstream_url` is the WS-scheme URL because that's
  # what operators expect when looking at WebSocket recordings.
  defp build_websocket_url(parsed, path, _state) do
    url = build_request_url(parsed, path)

    cond do
      String.starts_with?(url, "https://") -> String.replace_prefix(url, "https://", "wss://")
      String.starts_with?(url, "http://") -> String.replace_prefix(url, "http://", "ws://")
      true -> url
    end
  end

  defp upstream_host_port(parsed) do
    headers_map = headers_list_to_map(parse_raw_request_headers(parsed.raw_headers))

    case Map.get(headers_map, "host") do
      nil ->
        {Map.get(parsed, :host, "unknown"), Map.get(parsed, :port, 0)}

      host_value when is_binary(host_value) ->
        case String.split(host_value, ":", parts: 2) do
          [h, p_str] ->
            case Integer.parse(p_str) do
              {p, _} -> {h, p}
              _ -> {h, 0}
            end

          [h] ->
            {h, 0}
        end
    end
  end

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
    request_headers_map = headers_list_to_map(parse_raw_request_headers(parsed.raw_headers))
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
    headers_map = headers_list_to_map(parse_raw_request_headers(parsed.raw_headers))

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

  # Same case-preserving + case-insensitive-deduplication shape as
  # `headers_pairs_to_map/1`, but for request headers. **Note**:
  # `Http1RequestParser` builds `parsed.headers` from
  # `:erlang.decode_packet(:httph_bin, ...)`, which canonicalizes case
  # ("X-MixedCase-Custom" → "X-Mixedcase-Custom") for unknown headers
  # and normalizes known ones. For byte-faithful recording fidelity we
  # MUST preserve the original case the client sent — those exact
  # bytes live in `parsed.raw_headers`, so callers should pass that
  # via `parse_raw_request_headers/1` rather than `parsed.headers`
  # directly. Existing call sites have been migrated; this helper
  # accepts whatever list it gets.
  defp headers_list_to_map(headers) do
    # Lowercase keys in the JSON map representation. Wire-level case is
    # preserved separately via the verbatim raw bytes forwarded to upstream
    # (and asserted by byte_faithful_header_case_test). The lowercase JSON
    # representation matches what the parse-reserialize path stores, which
    # keeps the system_controller test_id query (e.request_headers ->>
    # 'x-test-request-id') consistent across both paths.
    Enum.reduce(headers, %{}, fn {k, v}, acc ->
      lower = String.downcase(k)

      case Map.get(acc, lower) do
        nil -> Map.put(acc, lower, v)
        existing -> Map.put(acc, lower, existing <> ", " <> v)
      end
    end)
  end

  # Parse the raw header block (everything after the request line, up
  # to and including the terminating "\r\n\r\n") into a list of
  # `{original_case_name, value}` pairs. This bypasses the case-
  # normalizing `:httph_bin` decoder so recordings show the exact case
  # the client wrote on the wire — same principle byte-faithful uses
  # for forwarding (FR-002 generalized to recording fidelity).
  defp parse_raw_request_headers(raw_headers) when is_binary(raw_headers) do
    raw_headers
    |> String.split("\r\n")
    |> Enum.flat_map(fn line ->
      case String.split(line, ":", parts: 2) do
        [k, v] when k != "" -> [{String.trim(k), String.trim(v)}]
        _ -> []
      end
    end)
  end

  defp parse_raw_request_headers(_), do: []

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

  defp emit_ws_relay_stop(state, ws_summary) do
    :telemetry.execute(
      [:reactive_proxy, :byte_faithful, :websocket, :stop],
      %{
        duration_us: Map.get(ws_summary, :duration_us, 0),
        bytes_client_to_upstream: Map.get(ws_summary, :bytes_client_to_upstream, 0),
        bytes_upstream_to_client: Map.get(ws_summary, :bytes_upstream_to_client, 0)
      },
      %{
        tenant_id: state.tenant_id,
        transport: transport(state.inbound),
        close_reason: Map.get(ws_summary, :close_reason, :half_close)
      }
    )
  end

  defp emit_request_stop(parsed, response, duration_us, phases) do
    {host, port} = upstream_target(parsed)
    relay_phases = Map.get(response, :relay_phases, %{})

    request_body_bytes =
      case Map.get(response, :request_body_tee) do
        %BodyTee{total_size: n} -> n
        _ -> 0
      end

    response_body_bytes =
      case Map.get(response, :body_tee) do
        %BodyTee{total_size: n} -> n
        _ -> byte_size(response.body)
      end

    measurements =
      %{
        duration: duration_us,
        request_body_bytes: request_body_bytes,
        response_body_bytes: response_body_bytes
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
