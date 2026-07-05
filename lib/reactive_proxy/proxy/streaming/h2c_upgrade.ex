defmodule ReactiveProxy.Proxy.Streaming.H2cUpgrade do
  @moduledoc """
  RFC 7540 §3.2 HTTP/2 cleartext upgrade — streaming-native.

  Accepts an inbound HTTP/1.1 request with `Upgrade: h2c` headers,
  responds `101 Switching Protocols`, reads the client preface, builds
  the originating request as stream 1 of the new HTTP/2 connection,
  and hands the socket off to `H2HolderCodec`.

  This is the streaming-path counterpart to the legacy
  `http_proxy_server.ex:perform_h2c_upgrade/2` which hands off to the
  legacy `Http2Handler`. The streaming variant hands off to
  `H2HolderCodec` so the upgraded connection benefits from the bridge
  translator dispatch and the holder substrate.

  Contract: `specs/024-streaming-bridging/contracts/h2c-upgrade.md`.
  """

  require Logger
  import Bitwise

  alias ReactiveProxy.Proxy.Streaming.{H2HolderCodec, H2HpackCodecPair}
  alias ReactiveProxy.Proxy.Streaming.Bridge.HeaderTranslator

  @http2_preface "PRI * HTTP/2.0\r\n\r\nSM\r\n\r\n"

  # Floor for how long we wait for the client's 24-byte HTTP/2 connection
  # preface after sending `101 Switching Protocols`. The client has already
  # committed to the upgrade, so the preface should follow immediately; 5s
  # absorbs scheduling/RTT jitter without holding the socket indefinitely on a
  # client that sent `Upgrade: h2c` and then stalled. Overridable per call via
  # the `:preface_timeout_ms` opt for high-latency links.
  @default_preface_timeout_ms 5_000

  ## ── detection ─────────────────────────────────────────────────────────

  @doc """
  Return true iff the request headers carry the full RFC 7540 §3.2
  upgrade triplet: `Connection: Upgrade`, `Upgrade: h2c`, and a
  `HTTP2-Settings` header with a base64url-encoded payload.

  Missing `HTTP2-Settings` means the request is NOT a valid h2c upgrade
  — the caller should refuse with 400 per the contract; this function
  returns false to signal "not an upgrade I can handle."
  """
  @spec detect_upgrade?([{String.t(), String.t()}]) :: boolean()
  def detect_upgrade?(headers) when is_list(headers) do
    has_h2c_upgrade?(headers) and has_http2_settings?(headers)
  end

  defp has_h2c_upgrade?(headers) do
    upgrade_value = header_value(headers, "upgrade")
    connection_value = header_value(headers, "connection")

    not is_nil(upgrade_value) and
      String.downcase(upgrade_value) == "h2c" and
      not is_nil(connection_value) and
      String.contains?(String.downcase(connection_value), "upgrade")
  end

  defp has_http2_settings?(headers) do
    not is_nil(header_value(headers, "http2-settings"))
  end

  defp header_value(headers, name) do
    Enum.find_value(headers, fn {k, v} ->
      if String.downcase(k) == name, do: v
    end)
  end

  ## ── decode HTTP2-Settings ─────────────────────────────────────────────

  # Decode the `HTTP2-Settings` header value into a list of `{id, value}`
  # settings entries. base64url-decoded payload is a sequence of 6-byte
  # SETTINGS entries (2-byte id + 4-byte value) per RFC 7540 §6.5.
  #
  # Returns `{:ok, settings}` or `{:error, reason}`.
  #
  # `@doc false`: no production caller. RFC 7540 §3.2 does say the server
  # SHOULD treat the `HTTP2-Settings` payload as the client's initial SETTINGS,
  # but in this architecture it isn't needed: the synthesized stream-1 HEADERS
  # are consumed by THIS proxy's `H2HolderCodec` (its own HPACK decoder, sized
  # 4096 — see `build_stream1_frames/3`), not by the client's decoder, and the
  # codec negotiates SETTINGS with the client independently when it sends its
  # own SETTINGS frame. Clients also re-send the same values in their first
  # post-preface SETTINGS frame, so applying the hint here would be redundant.
  # `detect_upgrade?/1` only checks the header's presence. Public for the unit
  # tests that pin the payload parsing.
  @doc false
  @spec decode_http2_settings(String.t()) :: {:ok, list()} | {:error, atom()}
  def decode_http2_settings(header_value) when is_binary(header_value) do
    case Base.url_decode64(header_value, padding: false) do
      {:ok, payload} -> parse_settings_payload(payload, [])
      :error -> {:error, :base64_decode_failed}
    end
  end

  defp parse_settings_payload(<<>>, acc), do: {:ok, Enum.reverse(acc)}

  defp parse_settings_payload(<<id::16, value::32, rest::binary>>, acc) do
    parse_settings_payload(rest, [{id, value} | acc])
  end

  defp parse_settings_payload(_partial, _acc), do: {:error, :malformed_settings_payload}

  ## ── execute upgrade ───────────────────────────────────────────────────

  @doc """
  Execute the h2c upgrade. The caller has already parsed the H1 request
  and confirmed `detect_upgrade?/1`.

  Required `parsed_request` keys:
    * `:method`, `:path`, `:headers` — from the H1 request
    * `:host`, `:port` — resolved authority
    * `:scheme` — listener scheme (`"http"` or `"https"`)

  Required opts:
    * `:tenant_id`
    * `:upstream_scheme` — `:http` or `:https`
    * Optional `:client_ip`, `:inbound_connection_id`, `:bridge_opts`
  """
  @spec execute_upgrade(
          inbound_socket :: term(),
          parsed_request :: map(),
          pending_body_bytes :: binary(),
          tenant_id :: String.t(),
          opts :: keyword()
        ) :: {:ok, term()} | {:error, term()}
  def execute_upgrade(inbound_socket, parsed_request, pending_body_bytes, tenant_id, opts) do
    started_us = System.monotonic_time(:microsecond)

    preface_timeout_ms = Keyword.get(opts, :preface_timeout_ms, @default_preface_timeout_ms)

    with :ok <- send_101(inbound_socket),
         :ok <- read_client_preface(inbound_socket, preface_timeout_ms),
         {:ok, stream1_bytes} <-
           build_stream1_frames(
             parsed_request,
             pending_body_bytes,
             Keyword.get(opts, :upstream_scheme, :http)
           ) do
      duration_us = System.monotonic_time(:microsecond) - started_us

      :telemetry.execute(
        [:reactive_proxy, :streaming, :h2c_upgrade, :completed],
        %{system_time: System.system_time(), duration_us: duration_us},
        %{
          tenant_id: tenant_id,
          inbound_connection_id: Keyword.get(opts, :inbound_connection_id)
        }
      )

      # Hand off to H2HolderCodec — the stream 1 HEADERS (+ DATA) is
      # injected as `prefix_bytes` so the codec parses it as a normal
      # inbound H2 stream.
      holder_opts =
        [
          tenant_id: tenant_id,
          client_ip: Keyword.get(opts, :client_ip),
          upstream_scheme: Keyword.get(opts, :upstream_scheme, :http),
          entry_point: :h2c,
          inbound_connection_id: Keyword.get(opts, :inbound_connection_id),
          prefix_bytes: stream1_bytes,
          # Thread the PathSelector decision so the holder allocates per-stream
          # InspectionBuffers and runs Phase-B body-matcher dispatch — without
          # it, `body_inspection_required?(nil)` is false and mocks/spies/rules
          # that key off request BODY content silently never fire for an
          # h1→h2c-upgraded request (parity with the ALPN `run_holder_codec` path).
          streaming_decision: Keyword.get(opts, :streaming_decision),
          bridge_opts: Keyword.get(opts, :bridge_opts, []),
          # Thread per-proxy-user auth context so the upgraded H2 connection
          # keeps mock/spy version pinning, record opt-out, and auth_method /
          # proxy_user_id on its http_exchanges rows (parity with the ALPN path).
          auth_info: Keyword.get(opts, :auth_info)
        ]
        |> Enum.reject(fn {_, v} -> is_nil(v) end)

      H2HolderCodec.handle_connection(inbound_socket, holder_opts)
    else
      {:error, reason} = err ->
        :telemetry.execute(
          [:reactive_proxy, :streaming, :h2c_upgrade, :failed],
          %{system_time: System.system_time()},
          %{tenant_id: tenant_id, reason: reason}
        )

        Logger.warning("[H2cUpgrade] upgrade failed: #{inspect(reason)}")
        err
    end
  end

  ## ── steps ─────────────────────────────────────────────────────────────

  @doc false
  def send_101(socket) do
    response =
      "HTTP/1.1 101 Switching Protocols\r\n" <>
        "Connection: Upgrade\r\n" <>
        "Upgrade: h2c\r\n" <>
        "\r\n"

    case do_send(socket, response) do
      :ok -> :ok
      err -> {:error, {:send_101_failed, err}}
    end
  end

  defp read_client_preface(socket, timeout_ms) do
    case do_recv(socket, 24, timeout_ms) do
      {:ok, @http2_preface} ->
        :ok

      {:ok, other} ->
        Logger.warning("[H2cUpgrade] preface mismatch: #{inspect(other)}")
        {:error, :preface_mismatch}

      {:error, reason} ->
        {:error, {:preface_recv_failed, reason}}
    end
  end

  @doc """
  Build the H2 frame bytes for stream 1 (HEADERS [+ DATA]) from the
  parsed H1 request and any body bytes already received before the
  upgrade fired. Public for testability.
  """
  @spec build_stream1_frames(map(), binary(), :http | :https) ::
          {:ok, binary()} | {:error, term()}
  def build_stream1_frames(parsed_request, pending_body_bytes, upstream_scheme \\ :http) do
    request_line = {parsed_request.method, parsed_request.path, "HTTP/1.1"}

    # Compute the hop-by-hop set from the ORIGINAL headers, before stripping
    # `Connection`. `compute_hop_set/1` expands `Connection`'s value-list (e.g.
    # `Connection: upgrade, x-internal-token`), so any custom hop-by-hop field
    # named there is captured here. Once `Connection` is stripped below,
    # `h1_to_h2`'s own `compute_hop_set/1` can no longer see it, so those custom
    # fields would otherwise leak into the synthesized stream-1 H2 HEADERS.
    hop_set = HeaderTranslator.compute_hop_set(parsed_request.headers)

    # Strip upgrade-specific headers + the connection-scoped hop-by-hop set
    # before translation (per contract).
    filtered_headers =
      Enum.reject(parsed_request.headers, fn {k, _} ->
        lower = String.downcase(k)
        lower in ["upgrade", "http2-settings", "connection"] or lower in hop_set
      end)

    # `:scheme` must reflect the UPSTREAM connection scheme (RFC 7540 §8.1.2.3):
    # an h2c upgrade can bridge to a TLS (https) h2 upstream, and strict H2
    # servers reject `:scheme: http` on a TLS connection with PROTOCOL_ERROR.
    decoded_h2 = HeaderTranslator.h1_to_h2(request_line, filtered_headers, upstream_scheme)

    hpack = H2HpackCodecPair.new(4096, 4096)

    # `H2HpackCodecPair.encode/2` has no error shape — it always returns
    # `{:ok, …}` (HPAX raises rather than returning errors), so this match is
    # exhaustive; the type checker rejects a defensive `{:error, _}` clause
    # as dead code.
    {:ok, header_block, _new_hpack} = H2HpackCodecPair.encode(hpack, decoded_h2)

    has_body? = byte_size(pending_body_bytes) > 0
    end_stream? = not has_body?
    header_frames = encode_header_frames(header_block, end_stream?)

    bytes =
      if has_body? do
        header_frames <> encode_data_frames(pending_body_bytes)
      else
        header_frames
      end

    {:ok, bytes}
  end

  ## ── frame encoding ────────────────────────────────────────────────────

  # RFC 7540 §4.2: a frame may not exceed SETTINGS_MAX_FRAME_SIZE. The
  # codec consuming these synthesized stream-1 frames starts at the RFC
  # floor (16,384), so a pre-upgrade body larger than that must be split
  # across DATA frames — END_STREAM rides only on the last one.
  @max_frame_size 16_384

  # Encode the stream-1 header block as a HEADERS frame plus CONTINUATION
  # frame(s) when it exceeds @max_frame_size (RFC 7540 §4.3 / §6.2): a single
  # oversized HEADERS frame would be a FRAME_SIZE_ERROR at the consuming codec.
  # Large H1 request headers (big cookies / auth tokens) can exceed 16 KiB.
  # END_STREAM (when bodyless) rides the first HEADERS frame; END_HEADERS rides
  # only the last frame in the sequence.
  defp encode_header_frames(header_block, end_stream?) do
    end_stream_flag = if end_stream?, do: 0x1, else: 0
    encode_header_frames(header_block, end_stream_flag, _first? = true, [])
  end

  defp encode_header_frames(
         <<chunk::binary-size(@max_frame_size), rest::binary>>,
         end_stream_flag,
         first?,
         acc
       )
       when byte_size(rest) > 0 do
    # Not the last fragment → no END_HEADERS. First fragment is HEADERS (0x1)
    # and carries END_STREAM; subsequent fragments are CONTINUATION (0x9).
    {type, flags} = if first?, do: {0x1, end_stream_flag}, else: {0x9, 0x0}
    frame = encode_frame(type, flags, 1, chunk)
    encode_header_frames(rest, end_stream_flag, false, [frame | acc])
  end

  defp encode_header_frames(last, end_stream_flag, first?, acc) do
    # Final (or only) fragment carries END_HEADERS (0x4).
    {type, flags} =
      if first?, do: {0x1, 0x4 ||| end_stream_flag}, else: {0x9, 0x4}

    IO.iodata_to_binary(Enum.reverse([encode_frame(type, flags, 1, last) | acc]))
  end

  # Iodata accumulator (not `<>` recursion): a pathological client can
  # stream a large body before the upgrade fires, and per-step binary
  # concatenation would be O(n²) allocations over it.
  defp encode_data_frames(body), do: encode_data_frames(body, [])

  defp encode_data_frames(<<chunk::binary-size(@max_frame_size), rest::binary>>, acc)
       when byte_size(rest) > 0 do
    encode_data_frames(rest, [encode_frame(0x0, 0x0, 1, chunk) | acc])
  end

  defp encode_data_frames(last, acc) do
    IO.iodata_to_binary(Enum.reverse([encode_frame(0x0, 0x1, 1, last) | acc]))
  end

  defp encode_frame(type, flags, stream_id, payload) when is_binary(payload) do
    length = byte_size(payload)
    <<length::24, type::8, flags::8, 0::1, stream_id::31, payload::binary>>
  end

  ## ── socket helpers ────────────────────────────────────────────────────

  defp do_send(socket, data) when is_tuple(socket) and elem(socket, 0) == :sslsocket,
    do: :ssl.send(socket, data)

  defp do_send(socket, data), do: :gen_tcp.send(socket, data)

  defp do_recv(socket, len, timeout) when is_tuple(socket) and elem(socket, 0) == :sslsocket,
    do: :ssl.recv(socket, len, timeout)

  defp do_recv(socket, len, timeout), do: :gen_tcp.recv(socket, len, timeout)
end
