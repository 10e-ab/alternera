defmodule ReactiveProxy.Proxy.Streaming.Forwarder do
  @moduledoc """
  Orchestrates request/response flow on the streaming forwarding path.

  Given a `ReactiveProxy.Proxy.Streaming.PathSelector` decision and an
  inbound connection context, dispatches the request to the appropriate
  codec — `H1Codec` for HTTP/1.1, `H2Codec` for HTTP/2, or
  `WebSocketRelay` for the post-101 byte relay — allocates an
  `InspectionBuffer` when the tenant requires body inspection, and hands
  parsed views to the recorder.

  Spec: feature 023, FR-024..FR-027 (mocks/rules), FR-001..FR-008
  (forwarding fidelity), FR-014/FR-015 (streaming + backpressure).

  Contract: `specs/023-streaming-proxy/contracts/streaming-forwarder.md`.

  ## Status

  This is the public-API skeleton plus dispatch glue. The byte-level
  forwarding loops live in the codecs (`H1Codec`, `H2Codec`,
  `WebSocketRelay`) which were re-anchored from features 021/022 and
  already work end-to-end. Outstanding integration is in Phase 3.4:

    * **T044** — wire `handle_connection/3` into `HttpProxyServer`'s
      protocol dispatch, replacing the current `:byte_faithful` /
      `:parse_reserialize` branch with a `PathSelector` call followed by
      either this module (`:streaming`) or the existing legacy path
      (`:legacy`).

    * **T045** — verify `MintPoolHttpClient` checkout/return is invoked
      correctly for upstream connections opened by the streaming codecs.

    * **T046** — verify the recorder receives parsed views with
      `forwarding_mode: :streaming` and connection ids linked.

    * **T044/T046** — wire the InspectionBuffer feeder into the H1 and
      H2 body-tee paths (TODO sites left by T040 / T041).

  ## Public API

      handle_connection(inbound_socket, ctx, opts)

  Where `ctx` is a context map carrying:

    * `:decision` — a `PathSelector.decide/1` result of shape
      `{:streaming, %{codec: ..., transport: ..., inspection_buffer: ...}}`.
      A `{:legacy, _}` decision is a programming error here — the caller
      must dispatch legacy decisions to the parse-and-reserialize path.
    * `:tenant_id` — opaque tenant identifier (binary).
    * `:tenant_settings` — settings struct with `body_max_size_bytes`,
      `body_inspect_max_bytes`, etc.
    * `:client_ip` — source IP for recording.
    * `:auth_info` — authenticated proxy-credential / api-key context.
    * `:inbound_connection_id` — connection-row id for recording linkage.

  Returns `{:ok, summary}` on normal completion, `{:error, reason}`
  otherwise.
  """

  require Logger

  alias ReactiveProxy.Proxy.ByteFaithfulForward
  alias ReactiveProxy.Proxy.Streaming.H2Codec
  alias ReactiveProxy.Proxy.Streaming.InspectionBuffer

  @type ctx :: %{
          required(:decision) => {:streaming, map()},
          required(:tenant_id) => binary() | nil,
          optional(:tenant_settings) => map(),
          optional(:client_ip) => String.t(),
          optional(:auth_info) => term(),
          optional(:inbound_connection_id) => term(),
          optional(:upstream_socket) => term()
        }

  @doc """
  Dispatch an inbound connection to the appropriate streaming codec.

  The caller (T044's wiring in `HttpProxyServer`) is responsible for:

    * Calling `PathSelector.decide/1` to produce the decision.
    * Verifying the decision is `{:streaming, _}` before invoking this
      function. `{:legacy, _}` decisions go to the parse-and-reserialize
      path, not here.
    * Establishing the inbound connection (TLS handshake if applicable,
      protocol detection).
  """
  @spec handle_connection(:gen_tcp.socket() | :ssl.sslsocket(), ctx(), keyword()) ::
          {:ok, term()} | {:error, term()}
  def handle_connection(inbound_socket, %{decision: {:streaming, decision}} = ctx, opts \\ []) do
    start_time = System.monotonic_time(:native)
    emit_connection_start(ctx, decision)
    emit_exchange_start(ctx, decision)

    result =
      case decision.codec do
        :h1 ->
          dispatch_h1(inbound_socket, ctx, decision, opts)

        :h2 ->
          dispatch_h2(inbound_socket, ctx, decision, opts)

        :ws_relay ->
          # WebSocket upgrade is handled inside the H1 codec (101 ->
          # WebSocketRelay handoff). Treat :ws_relay decisions as h1
          # entry points; the relay kicks in post-101.
          dispatch_h1(inbound_socket, ctx, decision, opts)
      end

    emit_exchange_stop(ctx, decision, result)
    emit_connection_stop(ctx, decision, result, System.monotonic_time(:native) - start_time)
    result
  end

  ## Dispatch ---------------------------------------------------------------

  defp dispatch_h1(inbound_socket, ctx, decision, opts) do
    # The existing byte-faithful H1 forward path is the streaming H1 path
    # for feature 023 — it parses headers, tees body bytes, opens an
    # upstream connection (or checks one out of the pool when wired by
    # T045), and forwards verbatim. The label "byte_faithful" survives
    # the rename in T060.
    #
    # `streaming_decision` is threaded through so BFF can allocate an
    # `InspectionBuffer` per-request when the path-selector says
    # `inspection_buffer: :allocate`. T044.
    ByteFaithfulForward.handle_connection(
      inbound_socket,
      Map.get(ctx, :client_ip, "0.0.0.0"),
      Map.get(ctx, :tenant_id),
      Map.get(ctx, :auth_info),
      Keyword.merge([forwarding_mode: :streaming, streaming_decision: decision], opts)
    )
  end

  defp dispatch_h2(inbound_socket, ctx, decision, opts) do
    upstream_socket = Map.get(ctx, :upstream_socket)

    if upstream_socket == nil do
      # The H2 codec opens a single upstream connection and multiplexes
      # streams onto it. T045 will provide a pool checkout for this.
      Logger.warning(
        "[Streaming.Forwarder] H2 dispatch invoked without upstream_socket; pool checkout (T045) not yet wired."
      )
    end

    H2Codec.handle_connection(
      inbound_socket,
      upstream_socket,
      Keyword.merge(
        [
          tenant_id: Map.get(ctx, :tenant_id),
          inbound_connection_id: Map.get(ctx, :inbound_connection_id),
          forwarding_mode: :streaming,
          streaming_decision: decision
        ],
        opts
      )
    )
  end

  ## Inspection-buffer helpers ---------------------------------------------

  @doc """
  Allocate an inspection buffer if the path-selector decision says to.
  Returns `nil` when no buffer is needed — call sites should treat `nil`
  as "no body inspection on this exchange" and skip feed/complete.

  Encoding is the request's `Content-Encoding` mapped to one of
  `:identity | :gzip | :deflate | :br | :zstd`.
  """
  @spec maybe_allocate_buffer(map(), atom(), keyword()) :: InspectionBuffer.t() | nil
  def maybe_allocate_buffer(
        %{inspection_buffer: :allocate, inspection_cap_bytes: cap},
        encoding,
        opts
      )
      when is_integer(cap) and cap > 0 do
    InspectionBuffer.allocate(cap, encoding, opts)
  end

  def maybe_allocate_buffer(_decision, _encoding, _opts), do: nil

  ## Telemetry --------------------------------------------------------------

  defp emit_connection_start(ctx, decision) do
    :telemetry.execute(
      [:reactive_proxy, :streaming, :connection, :start],
      %{system_time: System.system_time()},
      %{
        tenant_id: Map.get(ctx, :tenant_id),
        transport: Map.get(decision, :transport),
        inbound_protocol: codec_to_inbound_protocol(decision.codec),
        entry_point: Map.get(decision, :entry_point),
        inbound_connection_id: Map.get(ctx, :inbound_connection_id)
      }
    )
  end

  defp emit_connection_stop(ctx, _decision, result, duration) do
    {reason, status} =
      case result do
        {:ok, _} -> {:normal, :ok}
        {:error, r} -> {:error, r}
        :ok -> {:normal, :ok}
        {:fallback, _} -> {:fallback, :fallback}
        _ -> {:unknown, :unknown}
      end

    :telemetry.execute(
      [:reactive_proxy, :streaming, :connection, :stop],
      %{duration: duration, bytes_in: 0, bytes_out: 0, exchange_count: 0},
      %{
        tenant_id: Map.get(ctx, :tenant_id),
        inbound_connection_id: Map.get(ctx, :inbound_connection_id),
        reason: reason,
        status: status
      }
    )
  end

  defp codec_to_inbound_protocol(:h1), do: :http1
  defp codec_to_inbound_protocol(:h2), do: :http2
  defp codec_to_inbound_protocol(:ws_relay), do: :websocket_upgrade

  defp emit_exchange_start(ctx, _decision) do
    :telemetry.execute(
      [:reactive_proxy, :streaming, :exchange, :start],
      %{system_time: System.system_time()},
      %{
        tenant_id: Map.get(ctx, :tenant_id),
        forwarding_mode: :streaming,
        inbound_connection_id: Map.get(ctx, :inbound_connection_id)
      }
    )
  end

  defp emit_exchange_stop(ctx, _decision, result) do
    status =
      case result do
        {:ok, _} -> :ok
        {:error, _} -> :error
        :ok -> :ok
        {:fallback, _} -> :fallback
        _ -> :unknown
      end

    :telemetry.execute(
      [:reactive_proxy, :streaming, :exchange, :stop],
      %{system_time: System.system_time()},
      %{
        tenant_id: Map.get(ctx, :tenant_id),
        forwarding_mode: :streaming,
        inbound_connection_id: Map.get(ctx, :inbound_connection_id),
        status: status
      }
    )
  end
end
