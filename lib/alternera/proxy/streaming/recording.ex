defmodule Alternera.Proxy.Streaming.Recording do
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

      # show the request in the monitor NOW, before the response exists
      :ok = Recording.emit_pending(acc, ctx)

      # request body bytes from inbound DATA frames (or trailers)
      acc = Recording.capture_request_data(acc, payload)
      acc = Recording.append_request_headers(acc, trailing_decoded)

      # response from upstream
      acc = Recording.capture_response_headers(acc, decoded)
      acc = Recording.capture_response_data(acc, payload)

      # at stream completion (END_STREAM observed or RST)
      {:ok, view} = Recording.emit(acc, ctx)

  `ctx` carries the connection-level fields (tenant, client_ip, alpn,
  inbound_connection_id, etc.) that the accumulator deliberately
  doesn't store — they're per-codec, not per-stream.

  How the exchange ENDED rides `ctx` too (feature 038):

    * `termination: {termination, reason}` — built with
      `Streaming.Termination` from the term the codec holds at the emit
      site. ABSENT means delivered. Every non-delivered termination bypasses
      the recording rate-limit / manual-pause gate (the old `failure?` flag
      is gone; a ctx that still carries it gets no bypass).
    * `termination_phase:` — optional hint (`:request_body` when the codec knows
      the upload was still in flight); otherwise derived from whether a
      response head was captured.
    * `undelivered_bytes:` — optional; response bytes captured but never
      written to the client (the H2 codec's window queue at reset).

  `status_code` is `acc.response_status` verbatim — nil when no head was ever
  captured. The proxy never substitutes a status (no nginx-style 499).

  Returns `{:ok, exchange_view}` on success (an in-memory map shaped
  like `Ash.get(HttpExchange, _, ...)` would return after the recorder
  finished its work — see `HttpExchangeRecorder.build_and_record_async/4`).
  Callers in the H1 pool path forward this view to
  `AutoMockCreator.create_test_from_view/4` to skip the
  exchange-row-poll race against the async DB commit.

  Returns `:noop` when no exchange row was recorded — either
  `ctx.tenant_id` is `nil` (matches the legacy `H2Codec` guard), the
  per-tenant rate-limit gate denied recording, or the build raised
  (logged and swallowed).
  """

  require Logger

  alias Alternera.AssistantTraffic
  alias Alternera.BodyStorage
  alias Alternera.CallCounts
  alias Alternera.Compression
  alias Alternera.DataRedactor
  alias Alternera.HeaderUtils
  alias Alternera.HttpUtils
  alias Alternera.LogSafe
  alias Alternera.Plugin.Body
  alias Alternera.Plugin.Provisional.Source
  alias Alternera.Proxy.BodyTee
  alias Alternera.Proxy.CorrelationHeader
  alias Alternera.Proxy.CredentialRedaction
  alias Alternera.Proxy.ExchangeMetadata
  alias Alternera.Proxy.ForwardedTarget
  alias Alternera.Proxy.HttpExchangeRecorder
  alias Alternera.Proxy.Interceptors.PipelineHook
  alias Alternera.Proxy.Interceptors.SimulationHook
  alias Alternera.Proxy.Interceptors.TestHook
  alias Alternera.Proxy.OriginalRequest
  alias Alternera.Proxy.OriginalResponse
  alias Alternera.Proxy.PassthroughStatsCollector
  alias Alternera.Proxy.RequestEnvironment
  alias Alternera.Proxy.Response
  alias Alternera.Proxy.Simulated
  alias Alternera.Proxy.Streaming.BodyRewrite
  alias Alternera.Proxy.Streaming.ExchangeHeads
  alias Alternera.Proxy.Streaming.HeaderFold
  alias Alternera.Proxy.Streaming.Termination
  alias Alternera.Proxy.TraceContext
  alias Alternera.RateLimiting.RateLimitChecker
  alias Alternera.Settings.Defaults
  alias Alternera.StreamBuffer
  alias Alternera.StreamTypes

  defmodule Accumulator do
    @moduledoc false
    defstruct request_headers: [],
              # True when the door hands over the parser's list, whose names
              # are lower case already (HTTP/1.1, `Http1Head`): the recorder
              # folds on them as they are and lower-cases none.
              request_names_lower?: false,
              request_body_tee: nil,
              request_url: nil,
              # Where the request was sent and the Host it was sent with,
              # when a pipeline moved it (`Proxy.ForwardedTarget`); nil on
              # every other recording, mocks included.
              forwarded_url: nil,
              forwarded_host: nil,
              record_id: nil,
              # The forwarding headers a reverse site dropped from the
              # client's request before sign-in and the pipelines
              # (`ReverseHeaders.drop_client_forwarding/1`), lower-case
              # names: set at `start_stream/1`, recorded in a column of
              # their own and read by nothing else.
              dropped_request_headers: [],
              # The stream's trace when it is not its own id
              # (`Proxy.TraceContext`): set at `start_stream/1` by a door
              # that knows it per stream (HTTP/2); the HTTP/1.1 door puts it
              # in the ctx instead. Either reaches the row.
              trace_id: nil,
              started_at: nil,
              started_mono: nil,
              # Monotonic reading taken the FIRST time
              # `capture_response_headers/2` runs — the moment the response
              # head exists, on every path (forward, mock, bridge). Emitted
              # as `first_byte_response_time_us` (stamp - started_mono).
              # First write wins: trailers routed through
              # `capture_response_headers/2` and re-entry must not move it.
              first_byte_mono: nil,
              # Monotonic reading of the LAST `capture_request_data/3` call —
              # last write wins, so with per-chunk captures it lands on the
              # final body chunk. Emitted as `request_body_received_us`
              # (stamp - started_mono): how long the client's upload took.
              # Nil for bodyless requests. One-shot capture sites that run
              # AFTER work that isn't part of the upload (a mock's response
              # delay, an upstream dial on the prebuffered path) must pass
              # the moment the body read actually completed via the `at`
              # argument, or the emitted value inflates by that work.
              request_last_byte_mono: nil,
              response_status: nil,
              response_headers: [],
              # `%{name_as_the_upstream_sent_it => lower_case_name}` from the
              # parse of its head (`put_response_names/2`): the recorder
              # finds an upstream name's lower-case form here instead of
              # lower-casing it again. A name not in it (one a step or the
              # door wrote) is lower-cased.
              response_names: %{},
              response_body_tee: nil,
              # The response body's first bytes as they came, kept apart
              # from the tee for a message source's empty-receive check
              # (`record_exchange: {:unless_empty_receive, _}`), which must
              # see the answer whether or not the tenant keeps bodies: `<<>>`
              # to start, `:overflow` past `@empty_receive_body_bytes`, nil
              # on every other recording.
              response_probe: nil,
              # Decoded trailing HEADERS from the upstream response.
              # Populated via `capture_response_trailers/2` — currently
              # the H1→H2 bridge translator routes H2 trailers through
              # this. Filtered through `DataRedactor` like regular
              # response headers at emit time.
              response_trailers: [],
              # Spy assertion result evaluated during the exchange
              # (H1 pool path). Carried on the accumulator — not a
              # process-dict side channel — so the codec's emit site
              # can thread `spy_test_info` into the recorder ctx
              # (T098). Opaque to Recording itself: `emit/2` never
              # reads it; the owning codec does.
              spy_result: nil,
              # Lazy body-tee config used by `capture_request_data/2` and
              # `capture_response_data/2` when the caller hasn't pre-
              # allocated tees. `nil` → legacy `BodyTee :discard` default
              # (size only, no inline content). When set, the tees are
              # initialized on first capture with the configured overflow
              # strategy + threshold so streaming-path recordings carry
              # `request_text_body` / `response_text_body` for inline
              # bodies and a proper `body_storage` truncation marker for
              # bodies past the threshold. Shape:
              #   %{on_overflow: :spill_to_file | :truncate | :discard,
              #     threshold: pos_integer(),
              #     tenant_id: binary() | nil,
              #     url: binary() | nil,
              #     request_content_type: binary() | nil,
              #     response_content_type: binary() | nil}
              body_storage_config: nil,
              # Streaming response-body decompressor + flag: decompress each response chunk BEFORE
              # the tee so a truncated large body is stored as readable DECODED
              # bytes (a JSON prefix) instead of an un-inflatable gzip prefix.
              # Initialized in `capture_response_headers/2` when the upstream
              # response carries a supported `content-encoding`, the tenant has
              # decompression enabled, AND the capture is `:truncate`-mode (the
              # only shape with the un-inflatable-prefix problem — see
              # `maybe_init_response_decompressor/2`). The
              # `response_decompressed?` flag is threaded to the recorder
              # (`private.body_decompressed`) so its commit-time pipeline does
              # NOT re-decompress. `nil` decompressor ⇒ store raw (identity /
              # unsupported / disabled / decode error / non-truncate capture).
              response_decompressor: nil,
              response_decompressed?: false,
              # Wire (on-the-wire, possibly still-compressed) byte count of the
              # response body: the raw payload bytes summed on EVERY capture
              # path plus `append_uncaptured_response_size/2`. When we
              # decompress at capture the tee holds DECODED bytes, so its size
              # no longer equals the wire size the recorder reports as
              # `response_body_size` — this tally is authoritative whenever
              # response bytes flowed through this module.
              response_wire_size: 0,
              # The matched Configuration steps' directives as the codec knew
              # them when the recording started (`start_stream/1`'s
              # `:directives`): what the pending row and the capture-time
              # decompression decide on. At emit the exchange's metadata
              # (`ctx.metadata.directives`) supersedes them, since a pipeline
              # decided by the request body applies after the head.
              directives: %{},
              # A response cache's copy of the upstream's body
              # (`Pipelines.Store.ResponseFill`, spec 062 S4), opened by the
              # door at the response head: `capture_response_data/2` feeds
              # it the payload as it came (before the capture-time
              # decompression), `capture_response_trailers/2` the trailers.
              # The door finalizes it where the body ended cleanly
              # (`finish_cache_fill/1`); `replace_response/4` and `emit/2`
              # discard what is left, so every other end gives it up.
              response_cache_fill: nil
  end

  @typedoc "Connection-level context the codec passes at emit time."
  @type ctx :: %{
          required(:tenant_id) => binary() | nil,
          optional(:client_ip) => binary() | nil,
          optional(:inbound_connection_id) => binary() | nil,
          optional(:alpn_protocol) => binary() | nil,
          optional(:stream_id) => pos_integer() | nil,
          optional(:multiplexed?) => boolean(),
          optional(:client_protocol) => binary(),
          optional(:metadata) => ExchangeMetadata.t()
        }

  @doc """
  Initialize an accumulator. Stamps `started_at` (wall) and
  `started_mono` (monotonic) at call time unless the caller supplies them.

  Pass `:started_at` / `:started_mono` when work that belongs to the exchange
  already happened before this call. The mock path is why they exist: a mock's
  configured response delay is slept inside `TestExecutor.execute/2`, which
  runs BEFORE the recording starts, so anchoring at call time stamped
  `requested_at` ~200ms after the client actually sent the request and reported
  `response_time_us` as the sub-millisecond tail — a 200ms mock looked instant
  in the monitor. Both values are per-request, so they cannot be recovered
  later; the codec has to hand them over.

  Opts:
    * `:request_headers` — decoded request headers (incl. pseudo-headers).
       May be empty and appended later.
    * `:request_url` — explicit URL when the codec already computed one;
       otherwise built from `:scheme`/`:authority`/`:path` at emit time.
    * `:record_id` — pre-allocated UUIDv7; otherwise generated at emit.
    * `:forwarded_url` / `:forwarded_host` — the URL the codec sent the
       request to and the Host it sent, passed only for a request whose
       target or Host a pipeline changed; recorded when not the client's
       (`Proxy.ForwardedTarget`).
    * `:request_names_lower?` — `true` when every name of
       `:request_headers` is lower case already (the HTTP/1.1 parser's
       list), so the recorder does not lower-case them again.
    * `:dropped_request_headers` — the forwarding headers a reverse site
       dropped from the client's request
       (`ReverseHeaders.drop_client_forwarding/1`), which
       `:request_headers` therefore lacks; recorded apart, redacted as the
       request headers are.

  Body-storage opts (all optional; pass them when the codec wants
  inline body bytes recorded for small bodies and a truncation marker
  for larger ones — i.e. `request_text_body` / `response_text_body`
  parity with the legacy parse-reserialize path):

    * `:on_overflow` — `:spill_to_file | :truncate | :discard`. When
      omitted the accumulator falls back to the legacy default
      (`:discard`: size tracked, no inline content). Pass
      `BodyStorage.overflow_strategy_for(url, tenant_id)` to honor the
      tenant's `save_large_payload_to_file_domains` allowlist.
    * `:threshold` — inline-vs-overflow boundary in bytes. Defaults to
      `BodyStorage.inline_threshold/0`.
    * `:tenant_id` — required for the `:spill_to_file` overflow path.
    * `:url` — used both as the `request_url` fallback and as input to
      the on-disk path scheme when overflow spills to file.
    * `:request_content_type` / `:response_content_type` — used to
      pick the on-disk file extension when overflow spills.
  """
  @spec start_stream(keyword()) :: Accumulator.t()
  def start_stream(opts \\ []) do
    %Accumulator{
      started_at: Keyword.get(opts, :started_at) || DateTime.utc_now(),
      started_mono: Keyword.get(opts, :started_mono) || System.monotonic_time(:microsecond),
      request_headers: Keyword.get(opts, :request_headers, []),
      request_names_lower?: Keyword.get(opts, :request_names_lower?, false),
      request_url: Keyword.get(opts, :request_url) || Keyword.get(opts, :url),
      forwarded_url: Keyword.get(opts, :forwarded_url),
      forwarded_host: Keyword.get(opts, :forwarded_host),
      record_id: Keyword.get(opts, :record_id),
      dropped_request_headers: Keyword.get(opts, :dropped_request_headers) || [],
      trace_id: Keyword.get(opts, :trace_id),
      body_storage_config: build_body_storage_config(opts),
      directives: Keyword.get(opts, :directives) || %{},
      response_probe: response_probe(Keyword.get(opts, :record_exchange))
    }
  end

  defp response_probe({:unless_empty_receive, _source}), do: <<>>
  defp response_probe(_record), do: nil

  @doc """
  The `record_exchange` a door's recording ctx carries for a request's
  `auth_info`: `false` when the call is not recorded, a message source's
  `{:unless_empty_receive, source}` (`Proxy.ForwardCall`), which `emit/2`
  settles once the answer is in, and `true` otherwise. Passed to
  `start_stream/1` too, which keeps the answer's first bytes for that check.
  """
  @spec record_exchange_of(map() | nil) :: boolean() | {:unless_empty_receive, module()}
  def record_exchange_of(auth_info) do
    case get_in(auth_info || %{}, [:record_exchange]) do
      false -> false
      {:unless_empty_receive, source} when is_atom(source) -> {:unless_empty_receive, source}
      _record -> true
    end
  end

  defp build_body_storage_config(opts) do
    case Keyword.get(opts, :on_overflow) do
      nil ->
        nil

      overflow when overflow in [:spill_to_file, :truncate, :discard] ->
        tenant_id = Keyword.get(opts, :tenant_id)
        request_headers = Keyword.get(opts, :request_headers, [])

        %{
          on_overflow: mock_recording_overflow(overflow, tenant_id, request_headers),
          threshold: Keyword.get(opts, :threshold, BodyStorage.inline_threshold()),
          max_size: recording_limit(tenant_id, request_headers),
          tenant_id: tenant_id,
          url: Keyword.get(opts, :url) || Keyword.get(opts, :request_url),
          request_content_type: Keyword.get(opts, :request_content_type),
          response_content_type: Keyword.get(opts, :response_content_type)
        }
    end
  end

  # A request carrying one of the auto-mock headers is going to have its
  # response body COPIED INTO A MOCK that later replays as a real response.
  # `:truncate` would cut that body at the inline threshold and the mock
  # would serve a 64 KB prefix as a complete 200 — valid-looking, silently
  # corrupt (a JSON consumer dies mid-token). The tenant's
  # `save_large_payload_to_file_domains` allowlist governs how much of a
  # body is worth RETAINING for the monitor; it must not decide how much of
  # a body a mock gets, so upgrade to `:spill_to_file` for exactly these
  # requests regardless of the allowlist.
  #
  # The exchange ROW is unaffected: `emit/2` realizes the spilled bytes and
  # hands them to the recorder, which still applies the allowlist and
  # truncates the persisted row when the host isn't listed — now honestly
  # marked (see `realize_body_if_needed/4`).
  #
  # Spilling needs a tenant to build the staging path, so a tenant-less
  # accumulator keeps whatever it asked for.
  defp mock_recording_overflow(:truncate, tenant_id, request_headers)
       when is_binary(tenant_id) do
    if auto_mock_view_consumer?(request_headers), do: :spill_to_file, else: :truncate
  end

  defp mock_recording_overflow(overflow, _tenant_id, _request_headers), do: overflow

  # The tenant's recording limit (`body_max_size_bytes`) caps what a tee
  # keeps; past it the body is recorded truncated. A request feeding
  # auto-mock is exempt for the reason above: the mock gets the whole body.
  # Without a tenant there is no limit to read (the global default included),
  # as without one the allowlist and redaction do not apply either.
  defp recording_limit(nil, _request_headers), do: nil

  defp recording_limit(tenant_id, request_headers) do
    if auto_mock_view_consumer?(request_headers),
      do: nil,
      else: Alternera.Settings.get_storage_setting(tenant_id, :body_max_size_bytes)
  end

  @doc """
  The response head's names as the upstream sent them, each with its
  lower-case form: `lower_case_name => name_as_sent`, the map the parse of
  the head built (`Http1Head.parse_header_lines_with_case/1`). The
  recorded names keep the upstream's spelling, and the recorder takes
  their lower-case form from here instead of lower-casing them again.
  """
  @spec put_response_names(Accumulator.t(), %{optional(binary()) => binary()}) ::
          Accumulator.t()
  def put_response_names(%Accumulator{} = acc, case_map) when case_map == %{}, do: acc

  def put_response_names(%Accumulator{} = acc, case_map) when is_map(case_map) do
    %{acc | response_names: Map.new(case_map, fn {lower, name} -> {name, lower} end)}
  end

  @doc "Append more decoded request headers (e.g. trailing-headers block)."
  @spec append_request_headers(Accumulator.t(), [{binary(), binary()}]) :: Accumulator.t()
  def append_request_headers(%Accumulator{} = acc, decoded) when is_list(decoded) do
    %{acc | request_headers: acc.request_headers ++ decoded}
  end

  @doc """
  Capture a chunk of request body bytes via `BodyTee`. No-op for empty input.

  Also stamps `request_last_byte_mono` (last write wins) — the
  `request_body_received_us` anchor. Callers that capture the body in one
  shot AFTER non-upload work already happened (mock delay, upstream dial)
  must pass the monotonic microsecond reading taken when the body read
  completed as `at`; per-chunk callers capturing at socket-read time can
  omit it.
  """
  @spec capture_request_data(Accumulator.t(), binary(), integer() | nil) :: Accumulator.t()
  def capture_request_data(acc, payload, at \\ nil)

  def capture_request_data(%Accumulator{} = acc, <<>>, _at), do: acc

  def capture_request_data(%Accumulator{} = acc, payload, at) when is_binary(payload) do
    tee = acc.request_body_tee || init_body_tee(acc, :request)

    %{
      acc
      | request_body_tee: BodyTee.capture(tee, payload),
        request_last_byte_mono: at || System.monotonic_time(:microsecond)
    }
  end

  @doc """
  Capture decoded response headers from upstream. Extracts
  `:status` pseudo-header into `:response_status` (idempotent —
  first non-nil status wins so trailers don't clobber it). The
  decoded list is appended verbatim to `:response_headers`; pseudo
  vs. regular split happens at emit time.

  Also stamps `first_byte_mono` on the FIRST call — this is the
  time-to-first-byte anchor emitted as `first_byte_response_time_us`.
  For a delayed mock the stamp lands after the `TestExecutor` sleep
  while `started_mono` is backdated to request arrival, so the mock's
  TTFB includes the configured delay — correct, and consistent with
  `response_time_us`, which includes it too.
  """
  @spec capture_response_headers(Accumulator.t(), [{binary(), binary()}]) :: Accumulator.t()
  def capture_response_headers(%Accumulator{} = acc, decoded) when is_list(decoded) do
    status = acc.response_status || extract_status(decoded)

    # Refresh `response_content_type` on the lazy body-storage config so
    # the response tee gets a useful on-disk extension if it spills to
    # file. The request tee's content-type was set at `start_stream/1`
    # time; the response one isn't known until the upstream replies.
    body_storage_config =
      case acc.body_storage_config do
        nil ->
          nil

        %{response_content_type: nil} = config ->
          %{config | response_content_type: extract_content_type(decoded)}

        config ->
          config
      end

    %{
      acc
      | response_headers: acc.response_headers ++ decoded,
        response_status: status,
        body_storage_config: body_storage_config,
        first_byte_mono: acc.first_byte_mono || System.monotonic_time(:microsecond)
    }
    |> maybe_init_response_decompressor(decoded)
  end

  @doc """
  Replaces the content type in the captured response headers with the
  one a pipeline body step set (`Streaming.BodyRewrite.put_content_type/2`:
  the name keeps its case, one is added when there was none), so the
  exchange records the head the client got. As with a response step that
  sets the header, the exchange's response content type is then the new
  one, while its response body is the upstream's.
  """
  @spec put_response_content_type(Accumulator.t(), String.t()) :: Accumulator.t()
  def put_response_content_type(%Accumulator{} = acc, content_type)
      when is_binary(content_type) do
    %{
      acc
      | response_headers: BodyRewrite.put_content_type(acc.response_headers, content_type)
    }
  end

  @owned_response_headers ["content-length", "transfer-encoding", "connection"]

  @doc """
  The recorded response headers with the ones the door wrote itself on
  the head it sent: the `Content-Length` or `Transfer-Encoding` of a mock,
  a pipeline's answer or a body the proxy re-framed, and the `Connection`
  it decided for the client's socket
  (`H1PoolForwarder.build_mock_response_bytes/5`,
  `build_buffered_response_head/4`, the bridge's `answer_in_place/4`),
  each named as written. Those three names are the door's on such a head:
  every builder strips what the upstream, the mock's author or the answer
  declared under them before writing its own, so the captured values under
  them go whatever `sent` carries, and the row says what was sent.
  """
  @spec put_response_sent_headers(Accumulator.t(), [{String.t(), String.t()}]) ::
          Accumulator.t()
  def put_response_sent_headers(%Accumulator{} = acc, sent) when is_list(sent) do
    kept =
      Enum.reject(acc.response_headers, fn {k, _v} ->
        HeaderUtils.lower_in?(to_string(k), @owned_response_headers)
      end)

    %{acc | response_headers: kept ++ sent}
  end

  @doc """
  The recorded response `content-length`, when the head declared one,
  replaced by the length of the body the codec sent in its place (a
  rewritten body on HTTP/2, `H2HolderCodec`'s `put_content_length/2`,
  which only ever updates a declared length). A head that declared none
  is left as it is: nothing was sent for it.
  """
  @spec replace_response_content_length(Accumulator.t(), non_neg_integer()) :: Accumulator.t()
  def replace_response_content_length(%Accumulator{} = acc, length) when is_integer(length) do
    headers =
      Enum.map(acc.response_headers, fn
        {k, _v} = header ->
          if HeaderUtils.lower?(to_string(k), "content-length"),
            do: {k, Integer.to_string(length)},
            else: header
      end)

    %{acc | response_headers: headers}
  end

  @doc """
  The recorded response headers with the header writes of response body
  steps applied (`ExchangeHeads.apply/2`), so the recording shows the head
  the client received.
  """
  @spec put_response_header_changes(Accumulator.t(), ExchangeHeads.changes()) :: Accumulator.t()
  def put_response_header_changes(%Accumulator{} = acc, []), do: acc

  def put_response_header_changes(%Accumulator{} = acc, changes),
    do: %{acc | response_headers: ExchangeHeads.apply(acc.response_headers, changes)}

  # Store the DECODED response body (not the compressed wire bytes) when the
  # upstream sent a supported `content-encoding` and the tenant has response
  # decompression enabled. The streaming codecs/bridges
  # otherwise stored the raw bytes, so a truncated compressed body ended up as
  # an un-inflatable gzip prefix in the monitor. Idempotent.
  #
  # Scoped to `:truncate`-mode captures — the only shape with that problem.
  # A `:spill_to_file` capture holds the COMPLETE wire bytes on disk, so the
  # recorder's commit-time pipeline (which is output-capped) decompresses it
  # fine; inflating it here instead would write unbounded DECODED bytes to the
  # staging file (a compressed body can legally inflate ~1000×). A `:discard`
  # tee throws the bytes away, so decompressing for it is pure waste.
  defp maybe_init_response_decompressor(%Accumulator{response_decompressor: d} = acc, _decoded)
       when d != nil,
       do: acc

  defp maybe_init_response_decompressor(
         %Accumulator{body_storage_config: %{on_overflow: :truncate}} = acc,
         decoded
       ) do
    with encoding when is_binary(encoding) <- response_content_encoding(decoded),
         true <- encoding not in ["", "identity"] and Compression.supported?(encoding),
         true <- response_decompression_enabled?(acc) do
      case Compression.streaming_decompress_init(encoding) do
        {:ok, stream} ->
          %{acc | response_decompressor: stream}

        {:error, reason} ->
          Logger.warning(
            "[Recording] failed to init streaming decompressor for #{inspect(encoding)}: " <>
              "#{inspect(reason)} — storing raw bytes"
          )

          acc
      end
    else
      _ -> acc
    end
  end

  defp maybe_init_response_decompressor(%Accumulator{} = acc, _decoded), do: acc

  # Single content-encoding value, lowercased. A comma-joined list (rare, e.g.
  # "gzip, br") or multiple content-encoding header lines aren't handled —
  # return nil so we store raw rather than mis-decode.
  defp response_content_encoding(decoded) do
    case Enum.filter(decoded, fn {k, _v} -> HeaderUtils.lower?(k, "content-encoding") end) do
      [{_k, v}] ->
        value = v |> HeaderUtils.lower_value() |> HeaderUtils.trim()
        if String.contains?(value, ","), do: nil, else: value

      _ ->
        nil
    end
  end

  # A Configuration step's `response_decompression` decides ahead of the
  # tenant's setting.
  defp response_decompression_enabled?(%Accumulator{
         directives: %{response_decompression: enabled}
       })
       when is_boolean(enabled),
       do: enabled

  defp response_decompression_enabled?(%Accumulator{body_storage_config: %{tenant_id: tid}})
       when is_binary(tid) do
    Alternera.Settings.get_enable_response_decompression(tid)
  end

  defp response_decompression_enabled?(_acc), do: true

  defp finish_response_decompressor(%Accumulator{response_decompressor: nil}), do: :ok

  defp finish_response_decompressor(%Accumulator{response_decompressor: stream}) do
    _ = Compression.streaming_decompress_finish(stream)
    :ok
  end

  # Stamp a pre-baked BodyTee storage map so the persisted row reflects the
  # capture-time decompression: `was_decompressed: true` and the WIRE size (the
  # tee counted decoded bytes). With decompression scoped to `:truncate`
  # captures, the only shape that reaches this with `decompressed?: true` is
  # the truncated-inline map; the first two clauses are defensive exclusions
  # all the same. A `realize_before_store` map's `size` feeds the recorder's
  # realization ceiling (a decoded-bytes cap — stamping the wire size would
  # neuter it), and the recorder re-derives both fields when it re-stores the
  # realized body. A `:capture_failed` marker lost its bytes; claiming
  # `was_decompressed: true` on it would misreport a failed capture as a
  # successful decode. No-op when we didn't decompress or there is no storage
  # map (small inline body).
  defp mark_response_storage_decompressed(
         {:ok, %{realize_before_store: true}} = storage,
         _decompressed?,
         _wire_size
       ),
       do: storage

  defp mark_response_storage_decompressed(
         {:ok, %{storage_type: :capture_failed}} = storage,
         _decompressed?,
         _wire_size
       ),
       do: storage

  defp mark_response_storage_decompressed({:ok, storage}, true, wire_size)
       when is_map(storage) do
    {:ok, %{storage | was_decompressed: true, size: wire_size}}
  end

  defp mark_response_storage_decompressed(storage, _decompressed?, _wire_size), do: storage

  defp extract_content_type(decoded) do
    Enum.find_value(decoded, fn {k, v} ->
      if HeaderUtils.lower?(k, "content-type"), do: v
    end)
  end

  @doc """
  Capture trailing HEADERS sent after the response body (HTTP/2
  trailing HEADERS, HTTP/1.1 chunked trailers). Appended to
  `:response_trailers` verbatim; trailers are redacted downstream in the
  recorder's async commit (regular response headers are redacted at emit
  time). Empty / nil inputs are no-ops.
  """
  @spec capture_response_trailers(Accumulator.t(), [{binary(), binary()}] | nil) ::
          Accumulator.t()
  def capture_response_trailers(%Accumulator{} = acc, nil), do: acc
  def capture_response_trailers(%Accumulator{} = acc, []), do: acc

  def capture_response_trailers(%Accumulator{} = acc, trailers) when is_list(trailers) do
    %{
      acc
      | response_trailers: acc.response_trailers ++ trailers,
        response_cache_fill: PipelineHook.fill_trailers(acc.response_cache_fill, trailers)
    }
  end

  @doc """
  Puts a response cache's fill (`Pipelines.Store.ResponseFill.open/2`) on
  the accumulator: the response body captured from here on is kept for it
  as well. A fill already there is discarded first; nil puts none.
  """
  @spec open_cache_fill(Accumulator.t(), PipelineHook.fill() | nil) :: Accumulator.t()
  def open_cache_fill(%Accumulator{} = acc, fill) do
    PipelineHook.discard_fill(acc.response_cache_fill, "aborted")
    %{acc | response_cache_fill: fill}
  end

  @doc "Whether a response cache keeps a copy of this response's body."
  @spec cache_fill?(Accumulator.t() | nil) :: boolean()
  def cache_fill?(%Accumulator{response_cache_fill: fill}), do: PipelineHook.fill_keeping?(fill)
  def cache_fill?(_acc), do: false

  @doc """
  The response body ended cleanly: the response cache's copy is stored
  (`ResponseFill.finalize/1`) and taken off the accumulator.
  """
  @spec finish_cache_fill(Accumulator.t()) :: Accumulator.t()
  def finish_cache_fill(%Accumulator{response_cache_fill: nil} = acc), do: acc

  def finish_cache_fill(%Accumulator{response_cache_fill: fill} = acc) do
    _ = PipelineHook.finalize_fill(fill)
    %{acc | response_cache_fill: nil}
  end

  @doc "Adds trailers to the response cache's copy only (not to the recording)."
  @spec cache_fill_trailers(Accumulator.t(), [{binary(), binary()}]) :: Accumulator.t()
  def cache_fill_trailers(%Accumulator{} = acc, []), do: acc

  def cache_fill_trailers(%Accumulator{} = acc, trailers),
    do: %{
      acc
      | response_cache_fill: PipelineHook.fill_trailers(acc.response_cache_fill, trailers)
    }

  @doc "The response cache's copy is given up: `reason` is its bypass reason."
  @spec discard_cache_fill(Accumulator.t(), String.t()) :: Accumulator.t()
  def discard_cache_fill(%Accumulator{response_cache_fill: nil} = acc, _reason), do: acc

  def discard_cache_fill(%Accumulator{response_cache_fill: fill} = acc, reason) do
    PipelineHook.discard_fill(fill, reason)
    %{acc | response_cache_fill: nil}
  end

  @doc """
  Replaces the response captured so far with `status`, `headers` (a
  decoded list, names in lower case) and `body`: what a codec does when a
  pipeline answered in place of the upstream's response
  (`Streaming.LocalAnswer`). The upstream's head is the pipeline meta's
  `original_response`; its body captured so far is discarded (a spilled
  file deleted).
  """
  @spec replace_response(Accumulator.t(), 100..599, [{String.t(), String.t()}], binary()) ::
          Accumulator.t()
  def replace_response(%Accumulator{} = acc, status, headers, body) do
    if acc.response_body_tee, do: BodyTee.discard(acc.response_body_tee)
    acc = discard_cache_fill(acc, "aborted")

    %{
      acc
      | response_status: nil,
        response_headers: [],
        response_names: %{},
        response_body_tee: nil,
        response_trailers: [],
        response_decompressor: nil,
        response_decompressed?: false,
        response_wire_size: 0,
        response_probe: if(acc.response_probe, do: <<>>)
    }
    |> capture_response_headers([{":status", Integer.to_string(status)} | headers])
    |> capture_response_data(body)
  end

  @doc "Capture a chunk of response body bytes via `BodyTee`. No-op for empty input."
  @spec capture_response_data(Accumulator.t(), binary()) :: Accumulator.t()
  def capture_response_data(%Accumulator{} = acc, <<>>), do: acc

  def capture_response_data(%Accumulator{} = acc, payload) when is_binary(payload) do
    acc = %{acc | response_cache_fill: PipelineHook.feed_fill(acc.response_cache_fill, payload)}

    # `response_wire_size` counts the raw (possibly compressed) payload bytes
    # on every path — it is the on-the-wire size `emit/2` reports, independent
    # of whether the tee stores raw or decoded bytes.
    %{
      acc
      | response_wire_size: acc.response_wire_size + byte_size(payload),
        response_probe: probe(acc.response_probe, payload)
    }
    |> do_capture_response_data(payload)
  end

  @doc """
  The body about to be captured is not the one the captured head
  describes: a pipeline's own answer, recorded as it was before the After
  steps that rewrote what went out (`H1PoolForwarder`). Its decoder
  follows `headers`, the answer's own head, in place of the one the
  captured head started.
  """
  @spec decode_response_as(Accumulator.t(), [{term(), term()}]) :: Accumulator.t()
  def decode_response_as(%Accumulator{} = acc, headers) do
    finish_response_decompressor(acc)
    headers = Enum.map(headers, fn {k, v} -> {to_string(k), to_string(v)} end)
    maybe_init_response_decompressor(%{acc | response_decompressor: nil}, headers)
  end

  @doc """
  The bytes that went out, as `emit/2` reports them, when the body
  captured is not what was sent (`decode_response_as/2`).
  """
  @spec put_response_wire_size(Accumulator.t(), non_neg_integer()) :: Accumulator.t()
  def put_response_wire_size(%Accumulator{} = acc, size) when is_integer(size) and size >= 0,
    do: %{acc | response_wire_size: size}

  @doc """
  Account for response bytes that crossed the wire but were never fed through
  `capture_response_data/2` — bridge paths forward body bytes directly to the
  peer socket and only hand the recorder a bounded prefix. Bumps the tee's
  total size via `BodyTee.add_uncaptured_size/2` (which also marks an inline
  capture truncated) AND the wire tally `emit/2` reports as
  `response_body_size`. No-op for sizes ≤ 0.
  """
  @spec append_uncaptured_response_size(Accumulator.t(), integer()) :: Accumulator.t()
  def append_uncaptured_response_size(%Accumulator{} = acc, size)
      when is_integer(size) and size > 0 do
    tee = acc.response_body_tee || BodyTee.init(on_overflow: :discard)

    %{
      acc
      | response_body_tee: BodyTee.add_uncaptured_size(tee, size),
        response_wire_size: acc.response_wire_size + size
    }
  end

  def append_uncaptured_response_size(%Accumulator{} = acc, _size), do: acc

  defp do_capture_response_data(%Accumulator{response_decompressor: nil} = acc, payload) do
    capture_into_response_tee(acc, payload)
  end

  # A `:truncate`-mode tee that has already overflowed only accounts size from
  # here on — the decoded bytes would be thrown away. Stop inflating (bounds
  # zip-bomb CPU, an early exit) but keep the wire tally and the already-set `response_decompressed?`:
  # the tee content is still the pure decoded prefix.
  defp do_capture_response_data(
         %Accumulator{
           response_decompressor: stream,
           response_body_tee: %BodyTee{truncated?: true}
         } =
           acc,
         payload
       ) do
    _ = Compression.streaming_decompress_finish(stream)

    %{acc | response_decompressor: nil}
    |> capture_into_response_tee(payload)
  end

  defp do_capture_response_data(%Accumulator{response_decompressor: stream} = acc, payload) do
    case Compression.streaming_decompress_chunk_capped(stream, payload, decode_budget(acc)) do
      {:ok, decoded, new_stream} ->
        %{acc | response_decompressor: new_stream, response_decompressed?: true}
        |> capture_into_response_tee(decoded)

      {:capped, decoded, new_stream} ->
        # The decoded output overran what the tee can still store (the budget
        # is one byte past the remaining inline room, so capturing this prefix
        # flips the tee to truncated). Stop inflating; subsequent chunks are
        # size-only via the truncated-tee clause above.
        _ = Compression.streaming_decompress_finish(new_stream)

        %{acc | response_decompressor: nil, response_decompressed?: true}
        |> capture_into_response_tee(decoded)

      {:error, reason} ->
        # Corrupt/undecodable mid-stream — stop decompressing.
        Logger.warning(
          "[Recording] response body decompression failed (#{inspect(reason)}); " <>
            "storing #{if acc.response_decompressed?, do: "decoded prefix", else: "raw bytes"}"
        )

        _ = Compression.streaming_decompress_finish(stream)
        handle_decode_failure(%{acc | response_decompressor: nil}, payload)
    end
  end

  # Nothing decoded yet: the tee is still pure raw bytes — store this and
  # subsequent chunks raw too, and keep `response_decompressed?` false so the
  # recorder still runs its own (best-effort) decode at commit.
  defp handle_decode_failure(%Accumulator{response_decompressed?: false} = acc, payload) do
    capture_into_response_tee(acc, payload)
  end

  # Earlier chunks already decoded into the tee, and their raw form is gone —
  # appending raw bytes now would persist mixed decoded+raw garbage that
  # nothing can ever decode. Keep the clean decoded prefix instead: account
  # this payload via `add_uncaptured_size` (which marks the inline capture
  # truncated; a truncated tee only accounts size for subsequent chunks) so
  # the row stays honest — readable decompressed content, `is_truncated:
  # true`, and the full wire size.
  defp handle_decode_failure(%Accumulator{} = acc, payload) do
    tee = acc.response_body_tee || init_body_tee(acc, :response)
    %{acc | response_body_tee: BodyTee.add_uncaptured_size(tee, byte_size(payload))}
  end

  defp capture_into_response_tee(%Accumulator{} = acc, <<>>), do: acc

  defp capture_into_response_tee(%Accumulator{} = acc, bytes) do
    tee = acc.response_body_tee || init_body_tee(acc, :response)
    %{acc | response_body_tee: BodyTee.capture(tee, bytes)}
  end

  # How many DECODED bytes this capture may still produce: one byte past the
  # tee's remaining inline room, so a genuinely-over-threshold body still
  # crosses the threshold and flips the tee to truncated (which both stops
  # later inflation and stamps the row's `is_truncated`). Bounds the transient
  # decoded output of a single highly-compressed chunk (deflate inflates up to
  # ~1032×) to roughly the inline threshold instead of the chunk's full
  # decoded size. The decompressor only exists for `:truncate` captures, so a
  # missing tee implies a `body_storage_config` with a threshold.
  defp decode_budget(%Accumulator{response_body_tee: %BodyTee{} = tee}) do
    max(tee.threshold - tee.acc_size, 0) + 1
  end

  defp decode_budget(%Accumulator{body_storage_config: %{threshold: threshold}}) do
    threshold + 1
  end

  # Lazily allocate a tee on first capture. With `body_storage_config`
  # the tee honors the tenant's overflow strategy + threshold, so inline
  # bytes are kept up to `threshold` and the recorder gets either inline
  # body content (small bodies) or a truncated/file storage record
  # (large bodies). Without config — the legacy default — the tee is
  # `:discard`, which only tracks size; useful for tests and any caller
  # that pre-allocates its own tee.
  defp init_body_tee(%Accumulator{body_storage_config: nil}, _direction) do
    BodyTee.init(on_overflow: :discard)
  end

  defp init_body_tee(%Accumulator{body_storage_config: config} = acc, direction) do
    content_type =
      case direction do
        :request -> config.request_content_type
        :response -> config.response_content_type
      end

    BodyTee.init(
      on_overflow: config.on_overflow,
      threshold: config.threshold,
      tenant_id: config.tenant_id,
      # Names the file: its side, so that a request and a response body of
      # one type are two files, and an id of its own without the exchange's.
      record_id: "#{acc.record_id || Uniq.UUID.uuid7()}-#{direction}",
      url: config.url || acc.request_url,
      content_type: content_type,
      max_size: Map.get(config, :max_size)
    )
  end

  @doc """
  Broadcast a PENDING row for this exchange: the monitor's HTTP tab shows it
  the moment the request is known and replaces it in place when `emit/2`
  records the completed exchange.

  This is the streaming path's equivalent of
  `HttpExchangeRecorder.broadcast_request/5`, whose only surviving callers are
  CONNECT's two failure branches. Without it a monitor row appears only once
  the response has finished, so a slow — or hanging — request is invisible for
  exactly as long as an operator most wants to see it.

  Nothing is written to the database. The row lives only in the LiveView
  stream, keyed on `acc.record_id`, until `emit/2` supersedes it. Callers MUST
  therefore pass an accumulator whose `record_id` is already allocated and
  stable for the request: a repeat broadcast of the same id (a pool retry
  re-running `start_stream`) then updates the same row instead of stranding a
  duplicate that nothing will ever complete.

  Gated like `emit/2` — no tenant, `record_exchange: false`, a manual recording
  pause or an exhausted rate-limit window all skip the broadcast, so a paused
  tenant never accumulates pending rows whose exchange is dropped at emit
  time. The gate is evaluated WITHOUT incrementing the rate-limit counters
  (`RateLimitChecker.http_recording_admitted?/1`); `emit/2` owns the increment.
  """
  @spec emit_pending(Accumulator.t(), ctx()) :: :ok
  def emit_pending(%Accumulator{record_id: nil}, _ctx), do: :ok
  def emit_pending(%Accumulator{}, %{tenant_id: nil}), do: :ok
  def emit_pending(%Accumulator{}, %{record_exchange: false}), do: :ok
  # A message source's call that may yet turn out an empty receive, which is
  # not recorded: no pending row that might never complete.
  def emit_pending(%Accumulator{}, %{record_exchange: {:unless_empty_receive, _source}}),
    do: :ok

  # A matched Configuration step turned recording off: no row to show.
  def emit_pending(%Accumulator{directives: %{record_exchange: false}}, _ctx), do: :ok

  def emit_pending(%Accumulator{} = acc, ctx) when is_map(ctx) do
    # The pending row exists for someone looking at the monitor. With nobody
    # on the tenant's HTTP stream, StreamBuffer would discard it, so ask first
    # and skip the header split and both redaction passes that build it.
    if pending_row_watched?(ctx.tenant_id) and
         RateLimitChecker.http_recording_admitted?(ctx.tenant_id) do
      do_emit_pending(acc, ctx)
    end

    :ok
  rescue
    e ->
      Logger.error(
        "[Streaming.Recording] failed to broadcast pending request: #{inspect(e)}",
        exch_id: acc.record_id,
        trace_id: log_trace(acc, ctx)
      )

      :ok
  catch
    :exit, reason ->
      Logger.error(
        "[Streaming.Recording] exit while broadcasting pending request: #{inspect(reason)}",
        exch_id: acc.record_id,
        trace_id: log_trace(acc, ctx)
      )

      :ok
  end

  defp pending_row_watched?(tenant_id) do
    tenant_id
    |> StreamTypes.normalize_tenant_id()
    |> StreamTypes.http_exchanges()
    |> StreamBuffer.watched?()
  end

  defp do_emit_pending(acc, ctx) do
    %{
      method: method,
      scheme: scheme,
      authority: authority,
      clean_path: clean_path,
      query_params: query_params,
      regular: regular
    } = split_request_headers(acc.request_headers)

    tenant_id_str = StreamTypes.normalize_tenant_id(ctx.tenant_id)
    scope = DataRedactor.scope(ctx.tenant_id, acc.directives)

    # Field-for-field what `ProxyMonitorLive.HttpTab.build_pending_exchange/1`
    # reads off the broadcast. Redacted with the same calls `do_emit/3` uses so
    # the pending row can never show a header or query param the completed row
    # would mask.
    pending = %{
      id: acc.record_id,
      method: method,
      url:
        (acc.request_url || build_url(scheme, authority, clean_path))
        |> DataRedactor.redact_url_query(scope),
      requested_at: acc.started_at,
      client_ip: Map.get(ctx, :client_ip),
      client_protocol: Map.get(ctx, :client_protocol, "HTTP/2"),
      tenant_id: tenant_id_str,
      request_headers:
        regular
        |> headers_to_map(request_names(acc))
        |> assistant_traffic_headers(ctx)
        |> DataRedactor.redact_headers(scope)
        |> redact_credential_headers(ctx),
      query_params: DataRedactor.redact_query_params(query_params, scope),
      # No body yet — broadcasting before the upload is read is the whole
      # point. A monitor body filter therefore can't match a pending row; the
      # completed row, which carries the body, is what satisfies it.
      request_body_preview: nil,
      direction: Map.get(ctx, :direction, :forward),
      # The live Trace and Correlation filters match a pending row too.
      trace_id: trace_id(acc, ctx),
      correlation_id: correlation_id(acc, ctx, regular, scope),
      simulation_run_id: Simulated.run_id(Map.get(ctx, :simulation))
    }

    # The head as the steps left it, with their secret references as the
    # settings write them, never stamped with the exchange's token
    # (`Pipelines.WireSecrets`); the completed row is unstamped by the
    # recorder.
    pending = PipelineHook.unstamp_term(pending)

    StreamBuffer.add_message(
      StreamTypes.http_exchanges(tenant_id_str),
      {:new_request, pending},
      %{tenant_id: tenant_id_str}
    )

    :ok
  end

  @doc """
  Emit the accumulated exchange via
  `HttpExchangeRecorder.record_exchange_async/3`.

  No-op when `ctx.tenant_id` is `nil` (matches the legacy guard).
  Wrapped in `try/rescue` so a recorder failure can never affect
  forwarding.

  `view: :lazy` in `opts` returns the view as a function that builds it.
  """
  @spec emit(Accumulator.t(), ctx(), keyword()) :: {:ok, map() | (-> map())} | :noop
  def emit(acc, ctx, opts \\ [])

  def emit(%Accumulator{} = acc, %{tenant_id: nil}, _opts) do
    acc = discard_cache_fill(acc, "aborted")
    finish_response_decompressor(acc)
    :noop
  end

  # Internal-token replays that opted out of recording: skip the row AND the
  # throughput telemetry, so a throwaway replay is fully invisible. Normal
  # traffic never sets this key (absent ⇒ record).
  def emit(%Accumulator{} = acc, %{record_exchange: false} = ctx, _opts) do
    acc = discard_cache_fill(acc, "aborted")
    count_simulated(acc, ctx)
    finish_response_decompressor(acc)
    :noop
  end

  def emit(%Accumulator{} = acc, ctx, opts) when is_map(ctx) do
    # A response cache's copy the door did not store by now is given up:
    # the body did not end cleanly (`finish_cache_fill/1`).
    acc = discard_cache_fill(acc, "aborted")

    # Release the streaming decompressor (zlib port / NIF resource) now that the
    # body is fully captured. (Abnormal paths that never reach emit rely on the
    # codec process's exit to reclaim it.)
    finish_response_decompressor(acc)

    # Per-exchange dashboard telemetry. Emitted for EVERY served
    # exchange — before the recording rate-limit gate below — because
    # the Live Monitor → Metrics tab counts requests served, not rows
    # persisted. `PerformanceMetrics` aggregates this into Total
    # Requests / Req·sec / the HTTP/1.1·HTTP/2 split / Total Request
    # Time. The legacy `HttpProxyServer` emitted the same event from
    # its response path independent of the recording gate; the
    # streaming path (now the default) emitted nothing, leaving the
    # whole tab dark.
    emit_total_request_telemetry(acc, ctx)

    # What the pipelines cost this exchange, for the Metrics tab's
    # Pipelines section. Counted like the request: every served exchange
    # a pipeline applied to, before the recording gate.
    emit_pipeline_telemetry(ctx)

    # The live counts behind alerts (`Alternera.CallCounts`): every served
    # exchange, recorded or not. One `persistent_term` read for a tenant
    # without systems. A simulated one counts in its run instead.
    if Map.get(ctx, :simulation), do: count_simulated(acc, ctx), else: count_call(acc, ctx)

    # Honor the tenant's rate-limit gate on SUCCESS recordings only.
    # `check_http_limit/1` returns `{:ok, :record}` and increments the
    # per-window counters; on manual pause or threshold breach it
    # returns `{:error, :rate_limited, _}` and we skip the row.
    #
    # TERMINATED recordings (`ctx.termination` present —
    # feature 038; set by `H1PoolForwarder.failure_ctx/3`, the H2 codec's
    # `release_stream/3` and the bridge equivalents) bypass the gate:
    # operators need to see aborted and failed exchanges in the monitor
    # regardless of recording-pause / rate-limit state, and counting them
    # against the rate-limit budget would deduct quota for traffic the
    # proxy didn't actually serve. Mirrors the legacy
    # `should_record_based_on_rate_limit/1` call sites in
    # `HttpProxyServer`, which only gated success rows.
    # The rate-limit gate runs INSIDE the protective block: the moduledoc
    # promises a recorder failure can never affect forwarding, and the gate
    # (a checker call into RateLimitManager) is part of the recorder, not
    # the forwarder. `catch :exit` additionally covers a GenServer.call
    # into a just-died manager, which `rescue` alone would let escape.
    try do
      case recording_gate(acc, ctx) do
        :admit ->
          do_emit(acc, ctx, opts)

        :rate_limited ->
          count_rate_limited_passthrough(acc, ctx)
          :noop

        :paused ->
          :noop

        :pipeline_declined ->
          drop_pending_row(acc, ctx)
          :noop

        :empty_receive ->
          :noop

        :head_only ->
          # Declined to the caller, as above: a view without its bodies would
          # make an empty mock of the exchange.
          {:ok, _view} = acc |> without_bodies() |> do_emit(head_only(ctx), opts)
          :noop
      end
    rescue
      e ->
        Logger.error(
          "[Streaming.Recording] failed to record exchange: #{inspect(e)}\n" <>
            LogSafe.stacktrace(__STACKTRACE__),
          exch_id: acc.record_id,
          trace_id: log_trace(acc, ctx)
        )

        :noop
    catch
      :exit, reason ->
        Logger.error("[Streaming.Recording] exit while recording exchange: #{inspect(reason)}",
          exch_id: acc.record_id,
          trace_id: log_trace(acc, ctx)
        )

        :noop
    end
  end

  # Emit `[:alternera, :hot_path, :total_request]` so the existing
  # `PerformanceMetrics` aggregator (and thus the Live Monitor Metrics
  # tab) picks up streaming-path traffic with no aggregator/UI changes.
  # `protocol` is the INBOUND protocol, matching the legacy path's
  # `:http1`/`:http2` tagging that drives the per-protocol split.
  defp emit_total_request_telemetry(%Accumulator{started_mono: nil}, _ctx), do: :ok

  defp emit_total_request_telemetry(%Accumulator{started_mono: started_mono} = acc, ctx) do
    duration = System.monotonic_time(:microsecond) - started_mono

    :telemetry.execute(
      [:alternera, :hot_path, :total_request],
      %{duration: duration},
      %{
        tenant_id: ctx.tenant_id,
        protocol: protocol_tag(ctx),
        status_class: status_class(acc.response_status),
        # Feature 038: an aborted exchange is still a request, but its
        # response time is not a latency sample — `PerformanceMetrics`
        # keeps the count and drops the duration when this is false.
        completed?: completed?(ctx)
      }
    )

    :ok
  rescue
    # Telemetry must never break forwarding/recording.
    _ -> :ok
  end

  # A simulated exchange's result, for its run (`Proxy.Simulated`): recorded
  # or not, and refused ones with why.
  defp count_simulated(acc, %{simulation: %Simulated{} = simulated} = ctx) do
    %{method: method, authority: authority} = split_request_headers(acc.request_headers)

    duration_us =
      if acc.started_mono, do: System.monotonic_time(:microsecond) - acc.started_mono, else: 0

    SimulationHook.count(simulated, %{
      method: method,
      host: URI.parse("//" <> authority).host || "",
      status: acc.response_status,
      duration_us: duration_us,
      refused: refused_reason(Map.get(ctx, :termination)),
      completed?: completed?(ctx)
    })
  rescue
    error ->
      Logger.error(
        "[Streaming.Recording] a simulated exchange was not counted: #{inspect(error)}"
      )

      :ok
  end

  defp count_simulated(_acc, _ctx), do: :ok

  defp refused_reason({:proxy_refused, reason}), do: reason
  defp refused_reason(_termination), do: nil

  # A draft's calls, and the ones its steps make, are somebody trying it: they
  # raise no alert and end none.
  defp count_call(_acc, %{draft_run?: true}), do: :ok

  defp count_call(%Accumulator{} = acc, %{tenant_id: tenant_id} = ctx) do
    if CallCounts.live(tenant_id) do
      target =
        acc.forwarded_url || acc.request_url || pseudo_value(acc.request_headers, ":authority")

      duration =
        if acc.started_mono, do: System.monotonic_time(:microsecond) - acc.started_mono

      # Built only for a system with own rules to match.
      request = fn -> match_request(acc, ctx) end
      CallCounts.count(tenant_id, target, request, acc.response_status, duration)
    end

    :ok
  end

  # The call as `Alternera.Matching` reads a request: the head the client
  # sent, its header names lower-cased (once, unless the door did), and who
  # sent it.
  defp match_request(%Accumulator{} = acc, ctx) do
    %{method: method, scheme: scheme, authority: authority, regular: regular} =
      split_request_headers(acc.request_headers)

    raw_path = pseudo_value(acc.request_headers, ":path") || "/"
    {path, query_string} = split_target(raw_path)
    lower? = acc.request_names_lower?

    headers =
      Enum.reduce(regular, %{}, fn {name, value}, map ->
        key = if lower?, do: name, else: HeaderUtils.entering_name(name)
        Map.update(map, key, value, &HeaderFold.join(key, &1, value))
      end)

    %{
      method: method,
      scheme: scheme,
      url: acc.request_url || build_url(scheme, authority, raw_path),
      path: path,
      query_string: query_string,
      headers: headers,
      client_ip: Map.get(ctx, :client_ip),
      auth_info: %{client_id: Map.get(ctx, :client_id)},
      # What an own rule's scope reads beside (`CallCounts.count/5`): the
      # client, the reverse site (for the API), and the pipelines applied
      # with the one whose Request step made the call (`ForwardCall`).
      client_id: Map.get(ctx, :client_id),
      reverse_site_id: Map.get(ctx, :reverse_site_id),
      pipeline_ids:
        Enum.reject([Map.get(ctx, :made_by) | applied_ids(Map.get(ctx, :metadata))], &is_nil/1),
      # The environment an own rule watches (nil for Live): what the door
      # set, else resolved as the recorder resolves it (cached).
      environment_id: call_environment(ctx)
    }
  end

  defp call_environment(ctx) do
    case Map.get(ctx, :environment) do
      {:ok, environment_id} ->
        environment_id

      _unset ->
        RequestEnvironment.resolve(Map.get(ctx, :client_id), Map.get(ctx, :reverse_site_id))
    end
  end

  defp applied_ids(%ExchangeMetadata{pipelines: pipelines}) when is_list(pipelines),
    do: for(pipeline <- pipelines, id = Map.get(pipeline, :id) || Map.get(pipeline, "id"), do: id)

  defp applied_ids(_metadata), do: []

  defp split_target(raw_path) do
    case String.split(raw_path, "?", parts: 2) do
      [path] -> {path, ""}
      [path, query] -> {path, query}
    end
  end

  # `[:alternera, :pipelines, :exchange]`: the exchange's
  # `pipeline_time` as measurements, and each applied pipeline's own share
  # (`ExchangeMetadata.pipeline_costs/1`) in the metadata.
  defp emit_pipeline_telemetry(%{tenant_id: tenant_id, metadata: %ExchangeMetadata{} = meta})
       when is_binary(tenant_id) do
    case ExchangeMetadata.put_pipeline_time(meta) do
      %ExchangeMetadata{
        pipeline_time: %{match: match, request: request, response: response} = time
      } = meta ->
        :telemetry.execute(
          [:alternera, :pipelines, :exchange],
          %{
            match_us: match,
            request_us: request,
            response_us: response,
            outbound_us: Map.get(time, :outbound) || 0,
            reductions: Map.get(time, :reductions) || 0,
            # 1 when a step ran work outside the BEAM, which `reductions`
            # leaves out: the Metrics tab marks a window that held one.
            outside: if(Map.get(time, :outside), do: 1, else: 0)
          },
          %{tenant_id: tenant_id, pipelines: ExchangeMetadata.pipeline_costs(meta)}
        )

      _no_pipeline ->
        :ok
    end
  rescue
    # Telemetry must never break forwarding/recording.
    e ->
      Logger.error("[Streaming.Recording] pipeline telemetry failed: #{inspect(e)}")
      :ok
  end

  defp emit_pipeline_telemetry(_ctx), do: :ok

  # Response-outcome bucket for the per-tenant 2xx/3xx/4xx/5xx counters
  # (feature 033, contract C3). `:none` covers an exchange that never got a
  # response head — an upstream dial failure, a client abort mid-request —
  # which is NOT the same as a 5xx and must not inflate the error rate.
  @doc """
  Response-outcome bucket for the per-tenant status counters.

  Public because `Streaming.WebSocketUpgrade` records its own exchanges (it
  never routes through `emit/2`) and must bucket them identically — two
  copies of these boundaries would drift.
  """
  # 1xx is its own class, not lumped with 2xx: on this proxy it is almost
  # entirely the WebSocket 101, and an operator reading "2xx" should not be
  # counting upgrades among completed request/response exchanges.
  def status_class(status) when is_integer(status) and status >= 100 and status < 200, do: :s1xx

  def status_class(status) when is_integer(status) and status >= 200 and status < 300, do: :s2xx
  def status_class(status) when is_integer(status) and status >= 300 and status < 400, do: :s3xx
  def status_class(status) when is_integer(status) and status >= 400 and status < 500, do: :s4xx
  def status_class(status) when is_integer(status) and status >= 500 and status < 600, do: :s5xx
  def status_class(_), do: :none

  # The length the response head declared, if any. Nil for chunked or
  # length-less responses and for exchanges with no head — the pair is only
  # read on non-delivered rows (a HEAD or 304 legitimately advertises more
  # than it delivers).
  defp advertised_length(response_headers_map) do
    case header_value_ci(response_headers_map, "content-length") do
      nil ->
        nil

      value ->
        case Integer.parse(HeaderUtils.trim(value)) do
          {n, ""} when n >= 0 -> n
          _ -> nil
        end
    end
  end

  # Feature 038: the codec's termination, classified. ABSENT means the
  # exchange completed, and completion has no value — `nil`, which is what
  # the column stores.
  defp termination(ctx) do
    case Map.fetch(ctx, :termination) do
      # An explicit nil is a codec saying "this one completed" — the same
      # statement as omitting the key, and NOT a term to classify.
      {:ok, nil} -> nil
      {:ok, term} -> Termination.classify(term)
      :error -> nil
    end
  end

  defp completed?(ctx), do: is_nil(termination(ctx))

  @doc """
  The fields of a recorder's prepared request that come from the
  exchange's metadata (`ExchangeMetadata`): the pipeline engine's
  bookkeeping, from which the recorder also writes the pipeline
  executions, the test decision window (absent when the request never
  reached matching, nil / `:skipped` on the row), and `metadata`, the facts
  the column of that name keeps (`ExchangeMetadata.facts/1`), with the
  pipelines' time (`ExchangeMetadata.put_pipeline_time/1`). Every
  recording path takes them from here (`Streaming.WebsocketUpgrade` too).
  """
  @spec exchange_fields(ExchangeMetadata.t()) :: map()
  def exchange_fields(%ExchangeMetadata{} = meta) do
    meta = ExchangeMetadata.put_pipeline_time(meta)

    %{
      pipelines_applied: meta.pipelines_applied,
      # How the exchange indexed its bodies, on every execution.
      matching_pipelines:
        PipelineHook.record_body_index(meta.pipelines, ExchangeMetadata.exchange(meta)),
      compiled_pipelines_version: meta.compiled_pipelines_version,
      pipeline_evaluation_time_us: meta.pipeline_evaluation_time_us,
      pipeline_evaluation_mode: meta.pipeline_evaluation_mode,
      # A matched Configuration step's `record_execution` decides ahead of
      # the compiled set's option.
      record_execution: Map.get(meta.directives, :record_execution, meta.record_execution),
      metadata: ExchangeMetadata.facts(meta)
    }
    |> maybe_put(:test_matching_time_us, meta.test_matching_time_us)
    |> maybe_put(:test_matching_mode, meta.test_matching_mode)
  end

  # What happened to the upstream (`http_exchanges.upstream`). An upstream
  # failure is the termination's, whoever answered after it (a dial that
  # failed before an HTTP/2 stream was promoted is answered on the local
  # serve path). A codec that served the exchange without dialling (a
  # pipeline's answer or failure on the request, a mock) says so with
  # `upstream_called: false`; a refusal over capacity, policy or a refused
  # address, or for an answer-only site's missing upstream, is decided
  # before the dial.
  # Otherwise a completed exchange was called, or replaced when a pipeline
  # answered over it. Nil when the client or the proxy ended the exchange
  # otherwise: the termination says how.
  defp upstream_outcome(ctx, meta) do
    case {termination(ctx), Map.get(ctx, :upstream_called, true)} do
      {{:upstream_aborted, _reason}, _called?} ->
        "failed"

      {_termination, false} ->
        "not_called"

      {{:proxy_refused, reason}, _called?}
      when reason in [
             :refused_capacity,
             :refused_policy,
             :refused_address,
             :no_upstream,
             :unauthenticated,
             :sign_in_blocked,
             :source_not_allowed,
             :draft_not_accepted,
             :rate_limited,
             :quota_exceeded,
             :loop_detected,
             :simulation_no_answer,
             :simulation_no_recording,
             :simulation_host,
             :simulation_write,
             :simulation_rate,
             :simulation_over,
             :simulation_login
           ] ->
        "not_called"

      {nil, true} ->
        if meta.answered_by == "pipeline", do: "replaced", else: "called"

      _other ->
        nil
    end
  end

  # Whether a pipeline's On error ran (`http_exchanges.on_error`), from the
  # executions the stop was recorded on (`StepOutcomes.record_stop/2`, the
  # engine's request-phase summary): `handled_by` names the pipeline whose
  # On error ran, `answered_by` beside it says it answered.
  defp on_error_outcome(meta) do
    summaries =
      meta.pipelines
      |> Enum.map(&get_in(&1, [Access.key(:execution_data, %{}), Access.key(:summary, %{})]))

    # `handlers` lists every On error tried, `handled_by` the one that
    # answered (nil when none did: the error then failed closed).
    cond do
      Enum.any?(summaries, &summary_value(&1, :handled_by)) -> "answered"
      Enum.any?(summaries, &handlers_ran?/1) -> "ran"
      true -> nil
    end
  end

  defp handlers_ran?(%{} = summary), do: match?([_ | _], Map.get(summary, :handlers))
  defp handlers_ran?(_summary), do: false

  defp summary_value(%{} = summary, key), do: Map.get(summary, key) != nil
  defp summary_value(_summary, _key), do: false

  # Where a terminated exchange ended: the codec's hint wins (it knows
  # when the upload was still in flight); otherwise a captured response head
  # means the body phase, no head means we were still waiting for it.
  defp termination_phase(_acc, _ctx, nil), do: nil

  defp termination_phase(acc, ctx, _termination) do
    Map.get(ctx, :termination_phase) || Termination.phase(acc.first_byte_mono != nil)
  end

  defp protocol_tag(%{client_protocol: "HTTP/2" <> _}), do: :http2
  defp protocol_tag(%{client_protocol: "HTTP/1" <> _}), do: :http1
  # Holder default is "HTTP/2"; anything unrecognized falls back to it.
  defp protocol_tag(_), do: :http2

  # `:admit` writes the row; `:paused` and `:rate_limited` both skip it. The
  # two skips are told apart because only the second is counted on the
  # Passthrough tab: a manual pause is an operator's choice, a ceiling is not.
  # A matched Configuration step's `record_exchange: false` declines a
  # completed exchange before the pause and the rate limit are asked, so no
  # window counter moves and nothing counts as rate-limited passthrough. A
  # terminated exchange is recorded whatever the step says.
  # A message source's receive that brought nothing, at a schedule's
  # `record_source_calls: :messages`, is declined like that too
  # (`empty_receive?/2`); a failed one is recorded.
  # A call that came in with an `Alternera-Draft` token is always recorded, so
  # that a tenant sees every use of one: where anything above skips the row,
  # it is written without the bodies.
  defp recording_gate(acc, %{draft: %{token_id: token_id}} = ctx) when is_binary(token_id) do
    case recording_gate(acc, Map.delete(ctx, :draft)) do
      :admit -> :admit
      _skipped -> :head_only
    end
  end

  defp recording_gate(acc, %{tenant_id: tenant_id} = ctx) do
    cond do
      not completed?(ctx) -> :admit
      Map.get(emit_directives(acc, ctx), :record_exchange) == false -> :pipeline_declined
      empty_receive?(acc, ctx) -> :empty_receive
      true -> gate_verdict(tenant_id)
    end
  end

  defp without_bodies(acc) do
    for tee <- [acc.request_body_tee, acc.response_body_tee], tee != nil, do: BodyTee.discard(tee)
    %{acc | request_body_tee: nil, response_body_tee: nil}
  end

  # What else of the exchange holds a body: the copies its steps rewrote, what
  # each step read and wrote (its execution), and what a spy compared.
  defp head_only(ctx) do
    meta = Map.get(ctx, :metadata) || %ExchangeMetadata{}
    directives = Map.put(meta.directives, :record_execution, false)

    ctx
    |> Map.put(:metadata, %{meta | rewritten_bodies: %{}, directives: directives})
    |> Map.delete(:spy_test_info)
  end

  # The most of an answer's body a source's empty-receive check sees: an
  # empty receive's answer is a few bytes, so a larger one holds messages.
  @empty_receive_body_bytes 65_536

  defp empty_receive?(acc, %{record_exchange: {:unless_empty_receive, source}}) do
    %{method: method, scheme: scheme, authority: authority, clean_path: path, regular: headers} =
      split_request_headers(acc.request_headers)

    request = %{
      method: method,
      url: acc.request_url || build_url(scheme, authority, path),
      headers: headers
    }

    response = %{
      status: acc.response_status,
      headers:
        Enum.reject(acc.response_headers, fn {name, _value} -> String.starts_with?(name, ":") end),
      body: small_response_body(acc.response_body_tee, acc.response_probe)
    }

    Source.empty_receive?(source, request, response)
  end

  defp empty_receive?(_acc, _ctx), do: false

  # The answer's body for the check: the tee's, decoded, when it holds the
  # whole of a small one; else the bytes as they came (`response_probe`);
  # nil when the answer was larger than the check looks at.
  defp small_response_body(
         %BodyTee{mode: :memory, truncated?: false, capture_failed?: false} = tee,
         _probe
       )
       when tee.acc_size <= @empty_receive_body_bytes,
       do: IO.iodata_to_binary(tee.acc)

  defp small_response_body(_tee, probe) when is_binary(probe), do: probe
  defp small_response_body(nil, nil), do: <<>>
  defp small_response_body(_tee, _probe), do: nil

  # The probe with `payload` added, until it holds more than the check looks at.
  defp probe(probe, payload) when is_binary(probe) do
    if byte_size(probe) + byte_size(payload) <= @empty_receive_body_bytes,
      do: probe <> payload,
      else: :overflow
  end

  defp probe(probe, _payload), do: probe

  # The directives at emit: the exchange's metadata, final once its
  # pipelines ran; the ones the recording started with when the codec
  # passed no metadata.
  defp emit_directives(%Accumulator{directives: started}, ctx) do
    case ctx do
      %{metadata: %ExchangeMetadata{directives: directives}} -> directives
      _no_metadata -> started
    end
  end

  # A pipeline decided by the request body turns recording off after the
  # pending row went out (`emit_pending/2` only knows the head's
  # directives): the monitor drops it (`ProxyMonitor.HttpTab`). Sent only
  # while someone watches the tenant's HTTP stream; an id the tab never
  # showed is ignored there.
  defp drop_pending_row(%Accumulator{record_id: id}, %{tenant_id: tenant_id})
       when is_binary(id) do
    Logger.debug(
      "[Streaming.Recording] skipping exchange: a pipeline's Configuration step turned recording off",
      exch_id: id
    )

    if pending_row_watched?(tenant_id) do
      tenant_id_str = StreamTypes.normalize_tenant_id(tenant_id)

      StreamBuffer.add_message(
        StreamTypes.http_exchanges(tenant_id_str),
        {:drop_pending_exchange, id},
        %{tenant_id: tenant_id_str}
      )
    end

    :ok
  end

  defp drop_pending_row(_acc, _ctx), do: :ok

  defp gate_verdict(tenant_id) do
    if RateLimitChecker.manually_paused?(tenant_id, :http) do
      # Debug level: pauses can span thousands of requests, but without any
      # trail "recording silently stopped" is undiagnosable from logs alone.
      Logger.debug(
        "[Streaming.Recording] skipping exchange: manual recording pause active for tenant #{tenant_id}"
      )

      :paused
    else
      case RateLimitChecker.check_http_limit(tenant_id) do
        {:ok, :record} -> :admit
        # The checker answers a pause set through the manager the same way
        # it answers a ceiling; keep the two apart here.
        {:error, :rate_limited, "manual_pause"} -> :paused
        {:error, :rate_limited, _reason} -> :rate_limited
      end
    end
  end

  # A request the ceiling kept out of the exchange table was still served in
  # full, so it is passthrough in the Passthrough tab's sense: forwarded, not
  # recorded. "rate_limited_http" is the reason the tab's Rate Limited card,
  # its Reason filter and the collector's host filter all read; nothing else
  # ever produced it. Bytes are not tracked here — the recorder only knows
  # the tee sizes, and they would be zero for a body the ceiling skipped.
  defp count_rate_limited_passthrough(acc, ctx) do
    response_time_us =
      if acc.started_mono, do: System.monotonic_time(:microsecond) - acc.started_mono, else: 0

    PassthroughStatsCollector.record_passthrough_request(ctx.tenant_id, %{
      type: :http_passthrough,
      host: passthrough_host(acc),
      status_code: acc.response_status || 0,
      bytes_sent: 0,
      bytes_received: 0,
      response_time_us: response_time_us,
      request_count: 1,
      reason: "rate_limited_http"
    })
  end

  # The bare host, the way the H1 forwarder reports its own passthrough rows
  # (`parsed.host`): no port, so one host does not split into two table rows.
  defp passthrough_host(acc) do
    case acc.request_url && URI.parse(acc.request_url) do
      %URI{host: host} when is_binary(host) and host != "" ->
        host

      _ ->
        acc.request_headers
        |> split_request_headers()
        |> Map.fetch!(:authority)
        |> String.replace(~r/:\d+$/, "")
    end
  end

  ## ── internals ──────────────────────────────────────────────────────────

  defp do_emit(acc, ctx, opts) do
    %{
      method: method,
      scheme: scheme,
      authority: authority,
      clean_path: clean_path,
      query_params: query_params,
      regular: regular
    } = split_request_headers(acc.request_headers)

    # What is redacted for this exchange: the tenant's lists, plus what its
    # matched Configuration steps add (`DataRedactor.Scope`). Every copy
    # below and in the recorder is redacted with it.
    directives = emit_directives(acc, ctx)
    scope = DataRedactor.scope(ctx.tenant_id, directives)

    # Redact request headers + query params at the streaming-path's
    # equivalent of `HttpExchangeRecorder.broadcast_request/4` (legacy
    # path). The recorder's `record_exchange/4` expects
    # `prepared_request.headers` and `prepared_request.query_params` to
    # be already redacted — only response headers and trailers are
    # re-redacted downstream. Without this step, `redact_headers` /
    # `redact_query_params` tenant settings are silently ignored on
    # the streaming path.
    request_headers_map =
      regular
      |> headers_to_map(request_names(acc))
      |> assistant_traffic_headers(ctx)
      |> DataRedactor.redact_headers(scope)
      |> redact_credential_headers(ctx)

    query_params = DataRedactor.redact_query_params(query_params, scope)

    {_resp_pseudo, resp_regular} =
      Enum.split_with(acc.response_headers, fn {k, _} -> match?(<<?:, _::binary>>, k) end)

    # The only redaction the response headers get: the recorder leaves them
    # alone (`headers_redacted` in `build_response_struct`), and the view a
    # mock is made from takes this map as it is.
    response_headers_map =
      resp_regular
      |> headers_to_map(acc.response_names)
      |> DataRedactor.redact_headers(scope)
      |> redact_credential_headers(ctx)

    response_time_us = System.monotonic_time(:microsecond) - acc.started_mono

    # Time to first byte of the response: stamped once in
    # `capture_response_headers/2`. Nil when no response head was ever
    # captured (e.g. upstream died before responding).
    first_byte_response_time_us =
      acc.first_byte_mono && acc.first_byte_mono - acc.started_mono

    # How long the client's upload took: request head → last request-body
    # byte, from the last `capture_request_data/3` stamp. Nil for bodyless
    # requests.
    request_body_received_us =
      acc.request_last_byte_mono && acc.request_last_byte_mono - acc.started_mono

    # 7.3: whether the exchange view we return will actually be consumed
    # with body content. Only the auto-mock hook reads it, and only when
    # the request carries a ALTERNERA-TEST-* header — for everything
    # else the view is dropped, so a file-spilled body's realization can
    # move into the recorder's async commit task instead of blocking this
    # (codec) process on File.read.
    sync_view? = auto_mock_view_consumer?(acc.request_headers)

    {request_body, request_original_size, request_body_storage, request_content_type_for_storage,
     request_body_truncated?} =
      BodyTee.to_recording_result(acc.request_body_tee, request_headers_map)
      |> realize_body_if_needed(scope, :request, sync_view?, false)
      |> redact_credential_body(ctx, request_headers_map)

    {response_body, response_tee_size, response_body_storage0, response_content_type_for_storage,
     response_body_truncated?} =
      BodyTee.to_recording_result(acc.response_body_tee, response_headers_map)
      |> realize_body_if_needed(scope, :response, sync_view?, acc.response_decompressed?)
      |> redact_credential_body(ctx, decoded_headers(response_headers_map, acc))

    # `response_body_size` records the on-the-wire size. `response_wire_size`
    # sums the raw payload bytes on every capture path (plus uncaptured bridge
    # remainders), so it is authoritative whenever response bytes flowed
    # through this module — the tee total can differ when the tee holds
    # DECODED bytes (capture-time decompression). Fall back to the tee size
    # for accumulators whose tees were fed directly.
    response_original_size =
      if acc.response_wire_size > 0, do: acc.response_wire_size, else: response_tee_size

    # A pre-baked BodyTee storage map (truncated-inline) is carried to the
    # recorder verbatim — it never passes through
    # `store_regular_response_body`, so it still claims `was_decompressed: false`
    # and a decoded `size`. When we decompressed at capture, correct both so the
    # persisted row reports the decompression and the wire size (parity with the
    # inline `store_regular_response_body` path and the SSL collector).
    response_body_storage =
      mark_response_storage_decompressed(
        response_body_storage0,
        acc.response_decompressed?,
        response_original_size
      )

    client_ip = Map.get(ctx, :client_ip) || "127.0.0.1"

    meta =
      (Map.get(ctx, :metadata) || %ExchangeMetadata{})
      |> ExchangeMetadata.put(:draft, Map.get(ctx, :draft))
      |> ExchangeMetadata.put(:simulation, Simulated.recorded(Map.get(ctx, :simulation)))

    recorded_url = acc.request_url || build_url(scheme, authority, clean_path)

    {forwarded_url, forwarded_host} =
      forwarded_target(acc, recorded_url, regular, authority, scope)

    prepared_request =
      %{
        record_id: acc.record_id || Uniq.UUID.uuid7(),
        method: method,
        # The query values the tenant redacts are redacted in the URL as in
        # `query_params`; the forwarded target was compared on the raw URL.
        # The URL is the client's, except for a Request step's call, whose
        # URL its step built.
        url: DataRedactor.redact_url_query(recorded_url, scope),
        headers: request_headers_map,
        query_params: query_params,
        body: request_body,
        client_ip: client_ip,
        user_agent: header_value_ci(request_headers_map, "user-agent"),
        requested_at: acc.started_at,
        user_id: nil,
        client_id: Map.get(ctx, :client_id),
        # Who the client was (`Proxy.RecordedClient`): the codecs put it in
        # ctx as `client`.
        client_ref: get_in(ctx, [:client, :client_ref]),
        client_name: get_in(ctx, [:client, :client_name]),
        usage_plan_id: get_in(ctx, [:client, :usage_plan_id]),
        tenant_id: ctx.tenant_id,
        # `auth_method` is recorded as a string ("ip", "client")
        # for parity with the parse-reserialize path. Streaming
        # callers thread it via ctx — h1_pool_forwarder pulls it from
        # `state.auth_info`.
        auth_method: stringify_auth_method(Map.get(ctx, :auth_method)),
        auth_ip: client_ip,
        client_protocol: Map.get(ctx, :client_protocol, "HTTP/2"),
        original_body_size: request_original_size,
        inbound_connection_id: Map.get(ctx, :inbound_connection_id),
        # Traffic direction (feature 026). Reverse-ingress codecs put
        # `direction: :reverse` + `reverse_site_id` into ctx; forward
        # (explicit-proxy) ctx maps carry neither key, so the defaults
        # keep every forward row at :forward / nil.
        direction: Map.get(ctx, :direction, :forward),
        reverse_site_id: Map.get(ctx, :reverse_site_id),
        request_trailing_headers: [],
        # The redaction scope the recorder applies to the bodies, the
        # response headers and trailers, the rewritten copies and the
        # pipeline executions.
        redaction: scope,
        # Whether the recorder may decompress the response body: a
        # Configuration step's `response_decompression`, else the tenant's.
        response_decompression: Map.get(directives, :response_decompression),
        # How a rewritten copy over the inline threshold is kept: a
        # Configuration step's `large_body_recording`, else the tenant's
        # file-storage list (`RewrittenBodies.store/5`).
        large_body_recording: Map.get(directives, :large_body_recording)
      }
      # What the exchange's metadata says (`ExchangeMetadata`): the
      # engine's bookkeeping, the test decision window, and the facts the
      # `metadata` column keeps.
      |> Map.merge(exchange_fields(meta))
      # The environment the request ran in (`Proxy.RequestEnvironment`), as
      # the codecs put it in ctx from its `auth_info`; a request refused
      # before sign-in has none set, and the recorder resolves it itself.
      |> put_environment(Map.get(ctx, :environment))
      |> maybe_put(:simulation_run_id, Simulated.run_id(Map.get(ctx, :simulation)))
      |> maybe_put(:first_byte_response_time_us, first_byte_response_time_us)
      |> maybe_put(:request_body_received_us, request_body_received_us)
      # Realizing a truncated-inline capture drops the pre-baked storage map
      # (the recorder must re-run decompression/redaction), so the fact that
      # the bytes are a PREFIX travels separately — otherwise the row records
      # a 64 KB body as complete while `size` reports the full length.
      |> put_when_truncated(request_body_truncated?)
      |> maybe_put(:body_storage, request_body_storage)
      |> maybe_put(:content_type, request_content_type_for_storage)
      # T098: when the streaming-path codec evaluated a spy, the ctx
      # carries `spy_test_info` with the assertion result. The
      # recorder picks it up here and writes a `test_executions`
      # row linked to the exchange — same key the legacy parse-
      # reserialize path threads via
      # `HttpProxyServer.add_assertion_to_prepared_request/4`.
      |> maybe_put(:spy_test_info, Map.get(ctx, :spy_test_info))
      # Mock matches carry no `spy_test_info`; the mock-serve path threads
      # the matched test's id via `ctx.executed_test_id` so the recorder
      # stamps `test_executed: true` + `executed_test_id` (and writes a
      # `test_executions` row). Mirrors the spy path's `spy_test_info`.
      |> maybe_put(:executed_test_id, Map.get(ctx, :executed_test_id))
      |> maybe_put(:test_execution_id, Map.get(ctx, :test_execution_id))
      # A mock whose request assertions failed still SERVES; the flag rides
      # along so the row (and the monitor badge) can say "mocked, assertions
      # failed" instead of looking like a clean mock hit.
      |> maybe_put(:test_assertion_failed, Map.get(ctx, :test_assertion_failed))
      # The bodies a rule rewrote, decoded, so the exchange can show the body
      # before and after the rules; the recorder stores them next to the
      # originals (`HttpExchangeRecorder`, `rewritten_bodies`).
      |> maybe_put(:rewritten_bodies, rewritten_bodies(meta, ctx))
      # Where a pipeline sent the request, when not where the client asked
      # (`Proxy.ForwardedTarget`).
      |> maybe_put(:forwarded_url, forwarded_url)
      |> maybe_put(:forwarded_host, forwarded_host)
      # A pipeline answered the exchange itself (`Streaming.LocalAnswer`).
      |> maybe_put(:answered_by, meta.answered_by)
      # What happened to the upstream, and whether a pipeline's On error ran:
      # the monitor's badge and filters, without joining the executions.
      |> maybe_put(:upstream, upstream_outcome(ctx, meta))
      |> maybe_put(:on_error, on_error_outcome(meta))
      # The exchange whose pipeline's Request step made this call; only
      # `Proxy.ForwardCall` sets the ctx key.
      |> maybe_put(:parent_exchange_id, Map.get(ctx, :parent_exchange_id))
      # The trace, when it is not this exchange's own id: inherited from the
      # exchange that caused it, or adopted from the client's `traceparent`
      # (`Proxy.TraceContext`). From the ctx or the accumulator (`trace_id/2`).
      |> maybe_put(:trace_id, trace_id(acc, ctx))
      # The tenant's correlation header's value, from the head as forwarded
      # (`Proxy.CorrelationHeader`); nil when redacted.
      |> maybe_put(:correlation_id, correlation_id(acc, ctx, regular, scope))
      # The head as the client sent it, when a pipeline changed it
      # (`Proxy.OriginalRequest`); its headers and its URL's query redacted
      # as the forwarded ones are above.
      |> maybe_put(
        :original_request,
        meta.original_request
        |> OriginalRequest.for_storage(fn headers ->
          headers
          |> assistant_traffic_headers(ctx)
          |> DataRedactor.redact_headers(scope)
          |> redact_credential_headers(ctx)
        end)
        |> redact_original_url(scope)
      )
      # The forwarding headers the reverse site dropped from the client's
      # request, which neither `headers` nor `original_request` holds: the
      # pipelines never saw them. Redacted as the request headers are.
      |> maybe_put(:dropped_request_headers, dropped_request_headers(acc, scope, ctx))
      # The response headers as the upstream sent them, when a pipeline's
      # response step changed them (`Proxy.OriginalResponse`); redacted as
      # the recorded response headers are.
      |> maybe_put(
        :original_response,
        OriginalResponse.for_storage(meta.original_response, fn headers ->
          headers
          |> Enum.reject(fn {name, _value} -> String.starts_with?(name, ":") end)
          |> headers_to_map(acc.response_names)
          |> DataRedactor.redact_headers(scope)
          |> redact_credential_headers(ctx)
        end)
      )

    response_struct =
      build_response_struct(
        acc,
        ctx,
        response_headers_map,
        response_body,
        response_body_storage,
        response_content_type_for_storage,
        response_original_size,
        response_body_truncated?
      )

    case HttpExchangeRecorder.build_and_record_async(
           prepared_request,
           response_struct,
           response_time_us,
           0,
           opts
         ) do
      {:ok, view} -> {:ok, view}
      {:error, _} -> :noop
    end
  end

  # Split request headers into pseudo/regular and pull the request-line fields
  # (defaulting like the legacy path), returning them alongside the regular
  # headers for downstream redaction.
  defp split_request_headers(request_headers) do
    {pseudo, regular} =
      Enum.split_with(request_headers, fn {k, _} -> match?(<<?:, _::binary>>, k) end)

    path = pseudo_value(pseudo, ":path") || "/"
    {clean_path, query_params} = split_path_and_query(path)

    %{
      method: pseudo_value(pseudo, ":method") || "GET",
      scheme: pseudo_value(pseudo, ":scheme") || "http",
      authority: pseudo_value(pseudo, ":authority") || "",
      clean_path: clean_path,
      query_params: query_params,
      regular: regular
    }
  end

  # Assemble the recorder's `%Response{}` from the accumulated response state.
  defp build_response_struct(
         acc,
         ctx,
         response_headers_map,
         response_body,
         response_body_storage,
         response_content_type_for_storage,
         response_original_size,
         response_body_truncated?
       ) do
    # Verbatim: nil when no response head was ever captured (feature 038
    # retired the 0 sentinel — nothing was sent to the client, so nothing is
    # recorded as sent).
    response_status = acc.response_status

    term = termination(ctx)
    {termination, termination_reason} = term || {nil, nil}
    termination_phase = termination_phase(acc, ctx, term)

    # Feature 038, step 2. `response_original_size` is the wire size the row
    # records as `response_body_size` — bytes RECEIVED from upstream. On H1
    # and the H1→H2 bridge a byte is captured only after it was written to
    # the client, so received == delivered; the H2 codec captures before its
    # flow-control queue and reports what that queue still held at release.
    undelivered = Map.get(ctx, :undelivered_bytes, 0)
    response_delivered_bytes = max((response_original_size || 0) - undelivered, 0)
    response_advertised_bytes = advertised_length(response_headers_map)

    # An ABSENT `:upstream_protocol` means H2HolderCodec's non-bridged base
    # ctx (the only caller that relies on the default) — a genuine H2 fetch.
    # Every other ctx builder sets the key explicitly: H1PoolForwarder and
    # the bridge/refusal paths with the protocol actually spoken, and the
    # mock paths with nil ("no upstream contacted"), which is preserved all
    # the way to the row. A new H1-side ctx that forgets the key would
    # silently record HTTP/2.
    upstream_protocol = Map.get(ctx, :upstream_protocol, "HTTP/2")

    # Strip pseudo-headers (`:status`, etc.) from trailers — HTTP/2
    # trailing HEADERS MUST NOT carry pseudo-headers (RFC 7540 §8.1.2.1)
    # but defensive filtering keeps a misbehaving upstream from
    # polluting the recorded `response_trailing_headers`. The legacy
    # path's `trailers_to_map/1` would also drop them since pseudo keys
    # don't survive as regular response headers, but explicit is better
    # than implicit here.
    response_trailers =
      Enum.reject(acc.response_trailers, fn {k, _} ->
        String.starts_with?(k, ":")
      end)

    %Response{
      status: response_status,
      headers: response_headers_map,
      body: response_body,
      trailers: response_trailers,
      private: %{
        upstream_protocol: upstream_protocol,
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
        original_body_size: response_original_size,
        # True when this module already decompressed the body at capture (so the
        # tee holds decoded bytes). Signals the recorder to skip its commit-time
        # decompression — mirrors the collector's `was_decompressed`.
        body_decompressed: acc.response_decompressed?,
        # True when `body` is a PREFIX of the real response (BodyTee cut it at
        # the inline threshold) and the pre-baked storage map carrying
        # `is_truncated` had to be dropped so the recorder could redact. See
        # `realize_body_if_needed/4`.
        body_truncated: response_body_truncated?,
        # The recorder redacts them no second time. Not for a token fetch:
        # what `CredentialRedaction` put in them goes through it again.
        headers_redacted: Map.get(ctx, :redact_credentials) != true,
        # Feature 038: who ended the exchange, where and why. The byte pair
        # is filled in by the second step of the feature.
        termination: termination,
        termination_phase: termination_phase,
        termination_reason: termination_reason,
        response_delivered_bytes: response_delivered_bytes,
        response_advertised_bytes: response_advertised_bytes
      }
    }
    |> maybe_put_response_storage(response_body_storage)
    |> maybe_put_response_content_type(response_content_type_for_storage)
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

  # Builds the stored header map preserving the ORIGINAL header-name casing
  # (first-seen casing wins when the same name appears more than once with
  # different case — rare in practice). All consumers that look these up
  # (masking, matching, assertions, search) compare case-insensitively, so the
  # stored casing is purely for faithful display/replay.
  #
  # RFC 6265 §3: Set-Cookie MUST NOT be combined with comma folding (cookie
  # values legally contain commas — e.g. expires dates). For other headers,
  # RFC 7230 §3.2.2 allows comma-folding of duplicate field names.
  #
  # `names` gives each name's lower-case form without lower-casing it again
  # (`request_names/1`, `Accumulator`'s `response_names`): `:lower` when the
  # names are the parser's, lower case already, or a map from the spelling
  # the upstream sent to the parse's lower-case form. Only a name it does not
  # cover, one a step or the door wrote, is lower-cased here.
  defp headers_to_map(headers, names) do
    # Thread a `lowercased-name => first-seen original key` index alongside the
    # accumulator so duplicate-name folding is O(1) per header. The previous
    # `Enum.find(Map.keys(...))` rescanned + re-downcased every prior key on
    # each header — O(n²) on the per-exchange recording path.
    {map, _index} =
      Enum.reduce(headers, {%{}, %{}}, fn {k, v}, {acc, index} ->
        lower = lower_name(k, names)
        existing_key = Map.get(index, lower)

        cond do
          lower == "set-cookie" ->
            key = existing_key || k

            acc =
              Map.update(acc, key, [v], fn
                existing when is_list(existing) -> existing ++ [v]
                existing -> [existing, v]
              end)

            {acc, Map.put_new(index, lower, key)}

          existing_key ->
            {Map.update!(acc, existing_key, &HeaderFold.join(lower, &1, v)), index}

          true ->
            {Map.put(acc, k, v), Map.put(index, lower, k)}
        end
      end)

    map
  end

  defp lower_name(name, :lower), do: name

  defp lower_name(name, names) do
    case names do
      %{^name => lower} -> lower
      _ -> HeaderUtils.entering_name(name)
    end
  end

  defp request_names(%Accumulator{request_names_lower?: true}), do: :lower
  defp request_names(%Accumulator{}), do: %{}

  # Case-insensitive header lookup over an original-cased header map.
  defp header_value_ci(map, name) do
    HeaderUtils.get_header_case_insensitive(map, name)
  end

  defp build_url(scheme, authority, path), do: "#{scheme}://#{authority}#{path}"

  # The forwarded URL and Host to record (`Proxy.ForwardedTarget`), compared
  # with the client's: the recorded URL, and the recorded `:authority`, which
  # is the client's on every path. The recorded `host` header is only the
  # fallback: on HTTP/2 it is the header as forwarded, so a rewritten Host
  # compared with it would never differ. A forwarded Host is redacted as the
  # recorded `host` header would be.
  defp forwarded_target(%{forwarded_url: nil, forwarded_host: nil}, _url, _regular, _auth, _t),
    do: {nil, nil}

  defp forwarded_target(acc, recorded_url, regular, authority, scope) do
    recorded_host =
      authority ||
        Enum.find_value(regular, fn {name, value} ->
          if HeaderUtils.lower?(name, "host"), do: value
        end)

    {url, host} =
      ForwardedTarget.for_recording(
        acc.forwarded_url,
        acc.forwarded_host,
        recorded_url,
        recorded_host
      )

    {DataRedactor.redact_url_query(url, scope), host && redact_host(host, scope)}
  end

  defp redact_original_url(%{"url" => url} = original, scope),
    do: %{original | "url" => DataRedactor.redact_url_query(url, scope)}

  defp redact_original_url(original, _scope), do: original

  defp redact_host(host, scope) do
    %{"host" => host} |> DataRedactor.redact_headers(scope) |> Map.get("host", host)
  end

  defp split_path_and_query(path) do
    case :binary.split(path, HeaderUtils.question()) do
      [p] -> {p, %{}}
      [p, q] -> {p, parse_query_string(q)}
    end
  end

  # Delegates to the shared parser so streaming-recorded query_params match
  # the legacy recorder path (tolerant of bare keys / malformed pairs, which
  # `URI.decode_query` + blanket rescue dropped wholesale).
  defp parse_query_string(q), do: HttpUtils.parse_query_string(q)

  # The exchange's trace when it is not its own id: the HTTP/1.1 door stamps
  # it on the ctx, the HTTP/2 door on the stream's accumulator.
  defp trace_id(%Accumulator{trace_id: trace_id}, ctx), do: Map.get(ctx, :trace_id) || trace_id

  # The value of the tenant's correlation header on the forwarded request.
  # A site that adds the header does so on the wire, after this head was
  # taken: the codec's ctx says it does (`sends_correlation_id`), and the
  # value is then the exchange's id.
  defp correlation_id(acc, ctx, headers, scope) do
    CorrelationHeader.for_recording(headers, Map.get(ctx, :tenant_id), scope,
      exchange_id: acc.record_id,
      sends?: Map.get(ctx, :sends_correlation_id) == true
    )
  end

  # The trace for a log line's metadata: 32 hex, the exchange's own id when
  # it stores none (`Proxy.TraceContext`).
  defp log_trace(%Accumulator{record_id: nil}, _ctx), do: nil

  defp log_trace(acc, ctx),
    do: TraceContext.to_hex(trace_id(acc, ctx) || acc.record_id)

  defp put_environment(record, {:ok, environment_id}),
    do: Map.put(record, :environment_id, environment_id)

  defp put_environment(record, _unset), do: record

  defp maybe_put(map, _key, nil), do: map
  defp maybe_put(map, key, value), do: Map.put(map, key, value)

  # Only a TRUE truncation is worth recording; clauses rather than `|| nil` so
  # `do_emit/3` keeps its branch count down.
  defp put_when_truncated(map, true), do: Map.put(map, :body_truncated, true)
  defp put_when_truncated(map, _), do: map

  defp maybe_put_response_storage(response, nil), do: response

  defp maybe_put_response_storage(response, {:ok, _} = storage),
    do: Map.put(response, :body_storage, storage)

  defp maybe_put_response_content_type(response, nil), do: response

  defp maybe_put_response_content_type(response, content_type) do
    private = Map.get(response, :private, %{})
    %{response | private: Map.put(private, :content_type, content_type)}
  end

  # 7.3: the returned exchange view carries body content only for the
  # auto-mock create/update/delete hook — TestMatcher's three header names.
  # Presence check on the raw decoded header list (same source
  # `AutoMockDispatch.dispatch/4` later matches against).
  @auto_mock_header_names [
    "alternera-test-create",
    "alternera-test-update",
    "alternera-test-delete"
  ]

  defp auto_mock_view_consumer?(headers) when is_list(headers) do
    Enum.any?(headers, fn {k, _v} ->
      TestHook.control_header_key?(k) and HeaderUtils.lower_in?(k, @auto_mock_header_names)
    end)
  end

  # When `BodyTee` pre-bakes a `body_storage` map (file-spilled or
  # truncated-inline), `HttpExchangeRecorder` short-circuits and stores
  # the bytes verbatim — skipping its own decompression + redaction
  # pipeline. For compressed responses or tenants with redaction enabled,
  # that's wrong: a gzip body would land in storage compressed, and a
  # sensitive value in a 64KB-truncated form-body would never be
  # redacted. Detect those cases here and reroute through the recorder's
  # full pipeline:
  #
  #   * truncated-inline shapes carry their bytes in `storage.content` —
  #     realize in place (map juggling, no I/O);
  #   * file-spilled shapes would need a blocking `File.read` HERE, in the
  #     codec process, stalling every multiplexed stream (7.3). Unless the
  #     view is about to feed auto-mock (`sync_view?`), tag the storage
  #     `realize_before_store: true` and let `HttpExchangeRecorder`'s
  #     async commit task do the read + staging-file cleanup.
  defp realize_body_if_needed(
         {body, original_size, nil, ct},
         _scope,
         _side,
         _sync_view?,
         _decompressed?
       ),
       do: {body, original_size, nil, ct, false}

  defp realize_body_if_needed(
         {body, original_size, {:ok, storage} = bs, ct},
         %DataRedactor.Scope{tenant_id: tenant_id} = scope,
         side,
         sync_view?,
         decompressed?
       ) do
    redact? = DataRedactor.Scope.active?(scope, side)

    cond do
      not needs_recorder_pipeline?(storage, redact?, decompressed?) ->
        {body, original_size, bs, ct, false}

      # A spilled body past the realization ceiling is never read back into
      # memory (docs/design/WS_RECORDER_DROP_RETHINK.md audit). Without body patterns
      # it is stored VERBATIM (the file already holds the full bytes). With
      # them the recorder's async commit task redacts the file chunk by
      # chunk, also for a view that feeds auto-mock: that view never got a
      # body this large.
      Map.get(storage, :storage_type) == :file and staged_too_large?(storage, tenant_id) ->
        if redact?,
          do:
            {body, original_size, {:ok, Map.put(storage, :realize_before_store, true)}, ct, false},
          else: {body, original_size, bs, ct, false}

      Map.get(storage, :storage_type) == :file and not sync_view? ->
        {body, original_size, {:ok, Map.put(storage, :realize_before_store, true)}, ct, false}

      true ->
        content = read_body_storage(storage)
        drop_staging_file(storage)
        # Returning `nil` storage hands the bytes to the recorder's
        # decompression/redaction pipeline, which builds its own storage
        # result — and would stamp `is_truncated: false`. Carry the marker
        # out separately so the caller can thread it through; a truncated
        # capture is exactly `inline_threshold` bytes, so the recorder's own
        # "is this over the threshold?" test can never re-derive it.
        {content, original_size, nil, ct, Map.get(storage, :is_truncated, false) == true}
    end
  end

  @doc """
  The stored form of the forwarding headers a reverse site dropped from a
  request (`http_exchanges.dropped_request_headers`): a map by name, a
  name sent twice folded as a request header is, redacted under `scope`
  (`DataRedactor.scope/2`, or a tenant id). nil when none was dropped. The
  names are lower case: the doors drop from the parsed list.
  """
  @spec dropped_headers_for_storage([{String.t(), String.t()}] | nil, term()) :: map() | nil
  def dropped_headers_for_storage(dropped, _scope) when dropped in [nil, []], do: nil

  def dropped_headers_for_storage(dropped, scope) when is_list(dropped),
    do: dropped |> headers_to_map(:lower) |> DataRedactor.redact_headers(scope)

  defp dropped_request_headers(%Accumulator{dropped_request_headers: dropped}, scope, ctx) do
    case dropped_headers_for_storage(dropped, scope) do
      nil -> nil
      headers -> redact_credential_headers(headers, ctx)
    end
  end

  # An auth-profile token fetch (`ctx.redact_credentials`, carried on its
  # internal token) has its credentials redacted before the row is stored,
  # whatever the tenant's own redaction settings say.
  defp redact_credential_headers(headers, %{redact_credentials: true}),
    do: CredentialRedaction.redact_headers(headers)

  defp redact_credential_headers(headers, _ctx), do: headers

  # The assistant's own model call (`ctx.assistant_traffic`, carried on its
  # internal token) is recorded with the marker and its keys redacted; any
  # other request loses a marker its client sent, so no client can hide its
  # traffic from the assistant or pass as it (`AssistantTraffic`).
  defp assistant_traffic_headers(headers, ctx),
    do: AssistantTraffic.recorded_headers(headers, Map.get(ctx, :assistant_traffic) == true)

  # An exchange whose bodies carry credentials has them redacted field by
  # field (`CredentialRedaction`); a rewritten copy would carry them in the
  # clear, so none is kept.
  defp rewritten_bodies(_meta, %{redact_credentials: true}), do: nil

  defp rewritten_bodies(meta, _ctx) do
    case meta.rewritten_bodies do
      %{} = bodies when map_size(bodies) > 0 -> linked_bodies(bodies)
      _ -> nil
    end
  end

  # A rewritten body held in a file (`Plugin.Body`, a spool the codec
  # releases once the exchange is done) gets a name of its own for the
  # recorder (`Body.link/1`), made here, in the codec's process, before the
  # codec's release; the recorder renames it into place
  # (`RewrittenBodies.store/4`). A link that cannot be made leaves that side
  # unrecorded, logged.
  defp linked_bodies(bodies) do
    linked =
      Enum.flat_map(bodies, fn
        {side, %{body: {:file, path, _size} = held} = entry} ->
          case Body.link(held) do
            {:ok, link} ->
              [{side, %{entry | body: link}}]

            {:error, reason} ->
              Logger.error(
                "Recording: the rewritten #{side} body at #{path} cannot be kept: " <>
                  inspect(reason)
              )

              []
          end

        other ->
          [other]
      end)

    if linked == [], do: nil, else: Map.new(linked)
  end

  defp redact_credential_body(result, %{redact_credentials: true}, headers),
    do: CredentialRedaction.redact_recorded_body(result, headers)

  defp redact_credential_body(result, _ctx, _headers), do: result

  # A body decompressed at capture time is plaintext although the head still
  # names its coding.
  defp decoded_headers(headers, %Accumulator{response_decompressed?: true}),
    do: Map.reject(headers, fn {name, _} -> HeaderUtils.lower?(name, "content-encoding") end)

  defp decoded_headers(headers, _acc), do: headers

  # A file the tee cut at the tenant's recording limit (`is_truncated`)
  # holds at most that many bytes, whatever the body's whole `size`.
  defp staged_too_large?(storage, tenant_id) do
    size = Map.get(storage, :size) || 0

    kept =
      case {Map.get(storage, :is_truncated), tenant_id} do
        {true, tenant_id} when is_binary(tenant_id) ->
          case Alternera.Settings.get_storage_setting(tenant_id, :body_max_size_bytes) do
            limit when limit > 0 -> min(size, limit)
            _no_limit -> size
          end

        _whole ->
          size
      end

    kept > Defaults.max_decompressed_body_bytes()
  end

  # A capture_failed marker has no bytes to decompress or redact — keep the
  # honest pre-baked map (L1.5, docs/design/WS_RECORDER_DROP_RETHINK.md); rerouting
  # would strip the marker and record a plain empty body.
  defp needs_recorder_pipeline?(%{storage_type: :capture_failed}, _redact?, _decompressed?),
    do: false

  # Capture-time-decompressed content is already DECODED: the recorder
  # pipeline is only needed when body redaction would actually change the
  # bytes. Crucially, the truncated-compressed refusal below must NOT apply —
  # it exists for un-inflatable compressed prefixes, and a decoded prefix is
  # readable plaintext that would otherwise skip redaction entirely.
  defp needs_recorder_pipeline?(_storage, redact?, true), do: redact?

  # A TRUNCATED still-compressed capture must NOT be rerouted through the
  # recorder pipeline just to inflate it: gunzipping a truncated gzip/br/zstd
  # prefix is guaranteed to fail, after which the recorder would store the raw
  # prefix. Keep the honest pre-baked BodyTee map (which carries
  # `is_truncated: true`). Under body patterns it does go back: it cannot be
  # redacted, so the recorder does not keep it.
  defp needs_recorder_pipeline?(%{is_truncated: true, content_encoding: ce}, redact?, false)
       when is_binary(ce) and ce in ["gzip", "x-gzip", "deflate", "br", "zstd"],
       do: redact?

  defp needs_recorder_pipeline?(%{content_encoding: ce}, _redact?, false)
       when is_binary(ce) and ce in ["gzip", "x-gzip", "deflate", "br", "zstd"],
       do: true

  # `redact?` is whether the exchange's scope has body patterns for this
  # side (`DataRedactor.Scope.active?/2`). A scope with none (redaction
  # off, or on with an empty `redact_body_patterns` and no step adding
  # any) redacts headers and query params only — body bytes pass through
  # unchanged. Pulling a multi-MB body back from a staging file just to
  # run a no-op redaction would needlessly inflate storage churn and break
  # the `original_body_size` accounting on truncated-inline shapes.
  defp needs_recorder_pipeline?(_storage, redact?, false), do: redact?

  defp read_body_storage(%{storage_type: :file, file_path: path}) when is_binary(path) do
    case File.read(path) do
      {:ok, content} ->
        content

      {:error, reason} ->
        Logger.error(
          "[Streaming.Recording] failed to read staged body #{path}: #{inspect(reason)} — " <>
            "recording empty body"
        )

        <<>>
    end
  end

  defp read_body_storage(%{content: content}) when is_binary(content), do: content
  defp read_body_storage(_), do: <<>>

  defp drop_staging_file(%{storage_type: :file, file_path: path}) when is_binary(path) do
    _ = BodyStorage.remove_counted(path)
    :ok
  end

  defp drop_staging_file(_), do: :ok
end
