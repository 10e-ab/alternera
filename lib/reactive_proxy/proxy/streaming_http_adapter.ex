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

    * **A.1 (this commit)** — sync `request/5` for HTTP/1.1 outbound
      only. HTTP/2 outbound returns `{:error, :not_implemented}`.
    * **A.2** — sync `request/5` for HTTP/2 outbound via
      `H2ConnectionHolder`.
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
  alias ReactiveProxy.Proxy.Streaming.{H1Connection, H1ConnectionPool}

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
    * `:protocol_preference` — `:http1` honored. `:http2` not yet
      implemented in A.1 — returns `{:error, :not_implemented_h2}`.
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
    proto_pref = Keyword.get(opts, :protocol_preference, :http1)

    cond do
      is_nil(host) ->
        {:error, :invalid_url}

      proto_pref in [:http1, :auto] ->
        h1_request(tenant_id, scheme, host, port, path, method, headers, body, opts, timeout)

      proto_pref == :http2 ->
        {:error, :not_implemented_h2}

      true ->
        {:error, {:unknown_protocol_preference, proto_pref}}
    end
  end

  ## ── HTTP/1.1 outbound ────────────────────────────────────────────────

  defp h1_request(tenant_id, scheme, host, port, path, method, headers, body, opts, timeout) do
    pool_opts =
      opts
      |> Keyword.take([:connect_timeout_ms, :tls_opts, :size])

    case H1ConnectionPool.acquire(tenant_id, host, port, scheme, pool_opts) do
      {:ok, pool_pid} ->
        run_h1_transaction(pool_pid, host, port, path, method, headers, body, timeout)

      {:error, _} = error ->
        error
    end
  end

  defp run_h1_transaction(pool_pid, host, port, path, method, headers_in, body, timeout) do
    method_str = method |> to_string() |> String.upcase()
    request_line = [method_str, " ", path, " HTTP/1.1\r\n"]
    header_block = build_h1_header_block(headers_in, host, port, body)

    H1ConnectionPool.transaction(
      pool_pid,
      fn %H1Connection{} = conn ->
        with {:ok, conn} <- H1Connection.send_request_head(conn, request_line, header_block),
             {:ok, conn} <- maybe_send_h1_body(conn, body),
             {:ok, conn} <- H1Connection.send_body_eof(conn, nil),
             {:ok, status, resp_headers, _raw, conn} <-
               H1Connection.recv_response_head(conn, timeout),
             {:ok, raw_body, conn} <- recv_h1_body_to_buffer(conn, timeout) do
          # `recv_body_to` returns verbatim bytes — for chunked
          # responses that includes the chunk framing. Decode it
          # here so `%Response{}.body` matches the legacy
          # `MintPoolHttpClient.request/5` shape (just the payload).
          decoded =
            if chunked_response?(resp_headers) do
              decode_chunked_payload(raw_body)
            else
              raw_body
            end

          response = build_response(status, resp_headers, decoded)

          case H1Connection.confirm_drain(conn) do
            :ok -> {:ok, response, conn}
            :discard -> {:close, response}
            {:error, _} -> {:close, response}
          end
        else
          {:error, reason, _conn} -> {:error, reason}
          {:error, reason} -> {:error, reason}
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

  # H1Connection.recv_body_to/3 writes body bytes to an "inbound" sink
  # (socket OR 1-arity function). For the adapter we want the bytes in
  # memory as a binary — we pass a closure that appends to a buffer
  # held in the calling process's dictionary. The closure runs in the
  # SAME process as the adapter (H1Connection does not spawn), so this
  # is safe and avoids an extra Agent.
  defp recv_h1_body_to_buffer(conn, timeout) do
    buffer_key = make_ref()
    Process.put(buffer_key, [])

    sink = fn bytes ->
      Process.put(buffer_key, [Process.get(buffer_key), bytes])
      :ok
    end

    result =
      try do
        H1Connection.recv_body_to(conn, sink, timeout_ms: timeout)
      after
        # Captured iolist is consumed below; guard against leak if
        # recv raises.
        _ = Process.get(buffer_key)
      end

    captured = Process.delete(buffer_key) || []
    body_bin = IO.iodata_to_binary(captured)

    case result do
      {:ok, _bytes, new_conn} -> {:ok, body_bin, new_conn}
      {:error, reason, new_conn} -> {:error, reason, new_conn}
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
        {h or down == "host", c or down == "content-length",
         t or down == "transfer-encoding"}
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
        has_cl? or has_te? -> []
        is_binary(body) and byte_size(body) > 0 ->
          [["Content-Length: ", Integer.to_string(byte_size(body)), "\r\n"]]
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
      private: %{}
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
