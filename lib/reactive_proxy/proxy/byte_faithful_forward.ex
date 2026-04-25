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
  @upstream_connect_timeout 10_000
  @max_request_bytes 1_048_576
  @capture_max_bytes 1_048_576

  @type socket :: :gen_tcp.socket() | {:mock, pid}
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

    try do
      result = loop(state)
      cleanup(state)
      result
    rescue
      e ->
        Logger.error("ByteFaithfulForward crashed: #{inspect(e)}")
        cleanup(state)
        {:error, {:exception, e}}
    end
  end

  # --- main loop ---

  defp loop(state) do
    case read_request(state) do
      {:ok, parsed, rest, state} ->
        state = %{state | pipeline_buffer: rest}
        handle_request(parsed, state)

      {:error, :closed} ->
        :ok

      {:error, reason} ->
        Logger.warning("ByteFaithfulForward: read_request failed: #{inspect(reason)}")
        send_error(state.inbound, 400)
        {:error, reason}
    end
  end

  defp read_request(state) do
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
        case do_recv(state.inbound) do
          {:ok, more} -> read_request_loop(parser, more, state, total + byte_size(more))
          {:error, _} = err -> err
        end

      {:error, _} = err ->
        err
    end
  end

  # --- per-request dispatch ---

  defp handle_request(parsed, state) do
    case RoutingRuleEngine.apply_with_decision(parsed, state.tenant_id) do
      {:unchanged, _} ->
        forward_unchanged(parsed, state)

      {:transformed, _transformed} ->
        # TODO: hand off to existing parse-reserialize handler
        Logger.warning(
          "ByteFaithfulForward: rule transformation requires parse-reserialize fallback (not yet wired)"
        )

        send_error(state.inbound, 502)
        {:error, :fallback_not_wired}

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
    requested_at = DateTime.utc_now()
    started_us = System.monotonic_time(:microsecond)

    case ensure_upstream(state, parsed) do
      {:ok, state} ->
        case write_request_bytes(state.upstream, parsed, state.inbound) do
          {:ok, req_body} ->
            case relay_response(state.upstream, state.inbound) do
              {:ok, response} ->
                response_time_us = System.monotonic_time(:microsecond) - started_us

                safe_record(parsed, req_body, response, %{
                  state: state,
                  requested_at: requested_at,
                  response_time_us: response_time_us
                })

                if keep_alive?(parsed) do
                  loop(state)
                else
                  :ok
                end

              {:error, reason} ->
                Logger.warning("ByteFaithfulForward: response relay error: #{inspect(reason)}")
                send_error(state.inbound, 502)
                {:error, reason}
            end

          {:error, reason} ->
            Logger.warning("ByteFaithfulForward: request write error: #{inspect(reason)}")
            send_error(state.inbound, 502)
            {:error, reason}
        end

      {:error, reason} ->
        Logger.warning("ByteFaithfulForward: upstream connect failed: #{inspect(reason)}")
        send_error(state.inbound, 502)
        {:error, reason}
    end
  end

  defp write_request_bytes(upstream, parsed, inbound) do
    head = parsed.raw_request_line <> parsed.raw_headers

    with :ok <- do_send(upstream, head) do
      framing = Http1RequestParser.body_framing(parsed)

      case Http1BodyTee.stream(
             inbound,
             upstream,
             framing,
             {:memory, @capture_max_bytes},
             []
           ) do
        {:ok, captured} -> {:ok, captured || <<>>}
        {:error, _} = err -> err
      end
    end
  end

  # --- response relay ---
  #
  # Read response head from upstream, send to inbound verbatim, then copy body
  # to inbound according to its framing. Bytes go through unmodified. Captured
  # status, headers map, and body buffer are returned for recording — capture
  # is purely additive and never affects what is written to the inbound socket.

  defp relay_response(upstream, inbound) do
    case read_response_head(upstream, <<>>) do
      {:ok, head_bytes, framing, status, headers_map, body_carryover} ->
        with :ok <- do_send(inbound, head_bytes) do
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
                {:ok, %{status: status, headers: headers_map, body: body_bin}}
              end

            err ->
              err
          end
        end

      {:error, _} = err ->
        err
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
    {host, port} = parse_authority(parsed.host)

    case :gen_tcp.connect(
           String.to_charlist(host),
           port,
           [:binary, active: false, packet: :raw],
           @upstream_connect_timeout
         ) do
      {:ok, socket} ->
        {:ok, %{state | upstream: socket, upstream_addr: {host, port}}}

      {:error, _} = err ->
        err
    end
  end

  defp ensure_upstream(%{upstream_addr: {host, port}} = state, parsed) do
    {req_host, req_port} = parse_authority(parsed.host)

    if {req_host, req_port} == {host, port} do
      {:ok, state}
    else
      :gen_tcp.close(state.upstream)
      ensure_upstream(%{state | upstream: nil, upstream_addr: nil}, parsed)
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
      record_id: Ecto.UUID.generate(),
      method: parsed.method |> Atom.to_string() |> String.upcase(),
      url: build_request_url(parsed, path),
      headers: request_headers_map,
      query_params: query_params,
      body: req_body,
      client_ip: state.client_ip,
      user_agent: Map.get(request_headers_map, "user-agent"),
      requested_at: requested_at,
      user_id: nil,
      proxy_user_id: nil,
      tenant_id: state.tenant_id,
      auth_method: Map.get(state.auth_info, :method),
      auth_ip: state.client_ip,
      client_protocol: format_http_version(parsed.http_version),
      forwarding_mode: :byte_faithful,
      record_execution: false,
      original_body_size: byte_size(req_body),
      inbound_connection_id: nil,
      request_trailing_headers: []
    }

    response_struct = %{
      status: response.status,
      headers: response.headers,
      body: response.body,
      trailers: []
    }

    HttpExchangeRecorder.record_exchange_async(
      prepared_request,
      response_struct,
      response_time_us
    )
  end

  defp build_request_url(parsed, path) do
    "http://" <> parsed.host <> path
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

  defp cleanup(%{upstream: nil}), do: :ok

  defp cleanup(%{upstream: socket}) do
    case socket do
      {:mock, _} -> :ok
      _ -> :gen_tcp.close(socket)
    end
  end

  # --- socket abstraction (gen_tcp + mock) ---

  defp do_recv(socket), do: do_recv(socket, 0)

  defp do_recv({:mock, pid}, len) do
    GenServer.call(pid, {:recv, len, @recv_timeout}, @recv_timeout + 1_000)
  end

  defp do_recv(socket, len), do: :gen_tcp.recv(socket, len, @recv_timeout)

  defp do_send({:mock, pid}, data), do: GenServer.call(pid, {:send, data})
  defp do_send(socket, data), do: :gen_tcp.send(socket, data)
end
