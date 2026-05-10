defmodule ReactiveProxy.Proxy.Streaming.Recording do
  @moduledoc """
  Per-stream HTTP exchange accumulator + emitter for the streaming
  H2 codecs.

  ## Why this exists

  Both `Streaming.H2Codec` (legacy parse-and-reserialize) and
  `Streaming.H2HolderCodec` (FR-017b shared-upstream) need to emit
  recorded exchanges to `HttpExchangeRecorder` from inside the codec
  process — that's the only place per-stream identity is paired with
  decoded headers and body bytes. Pre-extraction this logic was
  duplicated in `H2Codec.do_emit_recording/3`; this module provides a
  single shape both codecs use.

  ## Lifecycle

  The codec keeps an `Accumulator` per active stream:

      acc = Recording.start_stream(request_headers: decoded_request_headers)

      # request body bytes from inbound DATA frames (or trailers)
      acc = Recording.capture_request_data(acc, payload)
      acc = Recording.append_request_headers(acc, trailing_decoded)

      # response from upstream
      acc = Recording.capture_response_headers(acc, decoded)
      acc = Recording.capture_response_data(acc, payload)

      # at stream completion (END_STREAM observed or RST)
      :ok = Recording.emit(acc, ctx)

  `ctx` carries the connection-level fields (tenant, client_ip, alpn,
  inbound_connection_id, etc.) that the accumulator deliberately
  doesn't store — they're per-codec, not per-stream.

  When `ctx.tenant_id` is `nil`, `emit/2` is a no-op (matches the
  legacy `H2Codec` guard).
  """

  require Logger

  alias ReactiveProxy.Proxy.BodyTee
  alias ReactiveProxy.Proxy.HttpExchangeRecorder
  alias ReactiveProxy.Proxy.Response

  defmodule Accumulator do
    @moduledoc false
    defstruct request_headers: [],
              request_body_tee: nil,
              request_url: nil,
              record_id: nil,
              started_at: nil,
              started_mono: nil,
              response_status: nil,
              response_headers: [],
              response_body_tee: nil,
              forwarding_mode_override: nil
  end

  @typedoc "Connection-level context the codec passes at emit time."
  @type ctx :: %{
          required(:tenant_id) => binary() | nil,
          optional(:client_ip) => binary() | nil,
          optional(:inbound_connection_id) => binary() | nil,
          optional(:alpn_protocol) => binary() | nil,
          optional(:stream_id) => pos_integer() | nil,
          optional(:multiplexed?) => boolean(),
          optional(:forwarding_mode_default) => atom(),
          optional(:client_protocol) => binary()
        }

  @doc """
  Initialize an accumulator. Stamps `started_at` (wall) and
  `started_mono` (monotonic) at call time.

  Opts:
    * `:request_headers` — decoded request headers (incl. pseudo-headers).
       May be empty and appended later.
    * `:request_url` — explicit URL when the codec already computed one;
       otherwise built from `:scheme`/`:authority`/`:path` at emit time.
    * `:record_id` — pre-allocated UUIDv7; otherwise generated at emit.
    * `:forwarding_mode_override` — overrides `ctx.forwarding_mode_default`
       for this stream (e.g. fallback path).
  """
  @spec start_stream(keyword()) :: Accumulator.t()
  def start_stream(opts \\ []) do
    %Accumulator{
      started_at: DateTime.utc_now(),
      started_mono: System.monotonic_time(:microsecond),
      request_headers: Keyword.get(opts, :request_headers, []),
      request_url: Keyword.get(opts, :request_url),
      record_id: Keyword.get(opts, :record_id),
      forwarding_mode_override: Keyword.get(opts, :forwarding_mode_override)
    }
  end

  @doc "Append more decoded request headers (e.g. trailing-headers block)."
  @spec append_request_headers(Accumulator.t(), [{binary(), binary()}]) :: Accumulator.t()
  def append_request_headers(%Accumulator{} = acc, decoded) when is_list(decoded) do
    %{acc | request_headers: acc.request_headers ++ decoded}
  end

  @doc "Capture a chunk of request body bytes via `BodyTee`. No-op for empty input."
  @spec capture_request_data(Accumulator.t(), binary()) :: Accumulator.t()
  def capture_request_data(%Accumulator{} = acc, <<>>), do: acc

  def capture_request_data(%Accumulator{} = acc, payload) when is_binary(payload) do
    tee = acc.request_body_tee || BodyTee.init(on_overflow: :discard)
    %{acc | request_body_tee: BodyTee.capture(tee, payload)}
  end

  @doc """
  Capture decoded response headers from upstream. Extracts
  `:status` pseudo-header into `:response_status` (idempotent —
  first non-nil status wins so trailers don't clobber it). The
  decoded list is appended verbatim to `:response_headers`; pseudo
  vs. regular split happens at emit time.
  """
  @spec capture_response_headers(Accumulator.t(), [{binary(), binary()}]) :: Accumulator.t()
  def capture_response_headers(%Accumulator{} = acc, decoded) when is_list(decoded) do
    status = acc.response_status || extract_status(decoded)
    %{acc | response_headers: acc.response_headers ++ decoded, response_status: status}
  end

  @doc "Capture a chunk of response body bytes via `BodyTee`. No-op for empty input."
  @spec capture_response_data(Accumulator.t(), binary()) :: Accumulator.t()
  def capture_response_data(%Accumulator{} = acc, <<>>), do: acc

  def capture_response_data(%Accumulator{} = acc, payload) when is_binary(payload) do
    tee = acc.response_body_tee || BodyTee.init(on_overflow: :discard)
    %{acc | response_body_tee: BodyTee.capture(tee, payload)}
  end

  @doc """
  Emit the accumulated exchange via
  `HttpExchangeRecorder.record_exchange_async/3`.

  No-op when `ctx.tenant_id` is `nil` (matches the legacy guard).
  Wrapped in `try/rescue` so a recorder failure can never affect
  forwarding.
  """
  @spec emit(Accumulator.t(), ctx()) :: :ok
  def emit(%Accumulator{} = _acc, %{tenant_id: nil}), do: :ok

  def emit(%Accumulator{} = acc, ctx) when is_map(ctx) do
    try do
      do_emit(acc, ctx)
    rescue
      e ->
        Logger.error(
          "[Streaming.Recording] failed to record exchange: #{inspect(e)}\n" <>
            Exception.format_stacktrace(__STACKTRACE__)
        )

        :ok
    end
  end

  ## ── internals ──────────────────────────────────────────────────────────

  defp do_emit(acc, ctx) do
    {pseudo, regular} =
      Enum.split_with(acc.request_headers, fn {k, _} -> String.starts_with?(k, ":") end)

    method = pseudo_value(pseudo, ":method") || "GET"
    scheme = pseudo_value(pseudo, ":scheme") || "http"
    authority = pseudo_value(pseudo, ":authority") || ""
    path = pseudo_value(pseudo, ":path") || "/"
    {clean_path, query_params} = split_path_and_query(path)

    request_headers_map = headers_to_map(regular)

    {_resp_pseudo, resp_regular} =
      Enum.split_with(acc.response_headers, fn {k, _} -> String.starts_with?(k, ":") end)

    response_headers_map = headers_to_map(resp_regular)
    response_status = acc.response_status || 0

    response_time_us = System.monotonic_time(:microsecond) - acc.started_mono

    {request_body, request_original_size, request_body_storage, request_content_type_for_storage} =
      BodyTee.to_recording_result(acc.request_body_tee, request_headers_map)

    {response_body, response_original_size, response_body_storage,
     response_content_type_for_storage} =
      BodyTee.to_recording_result(acc.response_body_tee, response_headers_map)

    client_ip = Map.get(ctx, :client_ip) || "127.0.0.1"

    prepared_request =
      %{
        record_id: acc.record_id || Uniq.UUID.uuid7(),
        method: method,
        url: acc.request_url || build_url(scheme, authority, clean_path),
        headers: request_headers_map,
        query_params: query_params,
        body: request_body,
        client_ip: client_ip,
        user_agent: Map.get(request_headers_map, "user-agent"),
        requested_at: acc.started_at,
        user_id: nil,
        proxy_user_id: Map.get(ctx, :proxy_user_id),
        tenant_id: ctx.tenant_id,
        # `auth_method` is recorded as a string ("ip", "proxy_user")
        # for parity with the parse-reserialize path. Streaming
        # callers thread it via ctx — h1_pool_forwarder pulls it from
        # `state.auth_info`.
        auth_method: stringify_auth_method(Map.get(ctx, :auth_method)),
        auth_ip: client_ip,
        client_protocol: Map.get(ctx, :client_protocol, "HTTP/2"),
        forwarding_mode: acc.forwarding_mode_override || Map.get(ctx, :forwarding_mode_default),
        record_execution: false,
        original_body_size: request_original_size,
        inbound_connection_id: Map.get(ctx, :inbound_connection_id),
        request_trailing_headers: []
      }
      |> maybe_put(:body_storage, request_body_storage)
      |> maybe_put(:content_type, request_content_type_for_storage)

    # `protocol_version` defaults to "HTTP/2" for back-compat with the
    # original H2 callers; H1 callers (FR-017a) MUST pass
    # `:upstream_protocol` to override so recordings don't mis-stamp the
    # upstream side.
    upstream_protocol = Map.get(ctx, :upstream_protocol, "HTTP/2")

    response_struct =
      %Response{
        status: response_status,
        headers: response_headers_map,
        body: response_body,
        trailers: [],
        private: %{
          protocol_version: upstream_protocol,
          protocol_negotiated: true,
          alpn_protocol: Map.get(ctx, :alpn_protocol),
          http2_stream_id: Map.get(ctx, :stream_id),
          http2_multiplexed: Map.get(ctx, :multiplexed?, false),
          outbound_connection_id: Map.get(ctx, :outbound_connection_id),
          # The streaming path uses `BodyTee :discard` for response
          # bytes (forwarded verbatim, never buffered). `body` ends up
          # as `<<>>`, but the actual byte count is on the tee. Thread
          # it through so the recorder can populate
          # `response_body_size` instead of recording 0 for every
          # streaming-path exchange.
          original_body_size: response_original_size
        }
      }
      |> maybe_put_response_storage(response_body_storage)
      |> maybe_put_response_content_type(response_content_type_for_storage)

    HttpExchangeRecorder.record_exchange_async(
      prepared_request,
      response_struct,
      response_time_us
    )

    :ok
  end

  # Match the existing `HttpProxyServer.auth_method_to_string/1`
  # vocabulary so streaming-path recordings join cleanly to legacy-path
  # rows in queries that filter on `auth_method`.
  defp stringify_auth_method(nil), do: nil
  defp stringify_auth_method("unknown"), do: nil
  defp stringify_auth_method(value) when is_atom(value), do: Atom.to_string(value)
  defp stringify_auth_method(value) when is_binary(value), do: value
  defp stringify_auth_method(_), do: nil

  defp pseudo_value(headers, key) do
    case List.keyfind(headers, key, 0) do
      {_, v} -> v
      _ -> nil
    end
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

  # RFC 6265 §3: Set-Cookie MUST NOT be combined with comma folding (cookie
  # values legally contain commas — e.g. expires dates). For other headers,
  # RFC 7230 §3.2.2 allows comma-folding of duplicate field names.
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

  defp build_url(scheme, authority, path), do: "#{scheme}://#{authority}#{path}"

  defp split_path_and_query(path) do
    case String.split(path, "?", parts: 2) do
      [p] -> {p, %{}}
      [p, q] -> {p, parse_query_string(q)}
    end
  end

  defp parse_query_string(""), do: %{}

  defp parse_query_string(q) do
    URI.decode_query(q)
  rescue
    _ -> %{}
  end

  defp maybe_put(map, _key, nil), do: map
  defp maybe_put(map, key, value), do: Map.put(map, key, value)

  defp maybe_put_response_storage(response, nil), do: response

  defp maybe_put_response_storage(response, {:ok, _} = storage),
    do: Map.put(response, :body_storage, storage)

  defp maybe_put_response_content_type(response, nil), do: response

  defp maybe_put_response_content_type(response, content_type) do
    private = Map.get(response, :private, %{})
    %{response | private: Map.put(private, :content_type, content_type)}
  end
end
