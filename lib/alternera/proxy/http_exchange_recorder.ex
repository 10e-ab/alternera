defmodule Alternera.Proxy.HttpExchangeRecorder do
  @moduledoc """
  Handles recording of HTTP exchanges (request + response) to the new combined table.
  This module broadcasts requests immediately without database INSERT,
  then INSERTs the complete exchange when the response is received.

  ## Buffering

  Rows are written through `Alternera.Proxy.ExchangeBuffer`, which batches
  them into bulk inserts and holds them in crash-surviving ETS until they are
  durable. It is on by default; switching it off

      config :alternera, :exchange_buffer_enabled, false

  falls back to one retrying insert per exchange straight from the recording
  task. Both paths honour never-drop (docs/design/WS_RECORDER_DROP_RETHINK.md), but
  the direct one only through a bounded retry ladder — see
  `Alternera.Proxy.RecordingRetry.insert_with_retry/3`.
  """

  require Logger
  alias Alternera.BinarySlice
  alias Alternera.BodyStorage
  alias Alternera.Compression
  alias Alternera.ContentTypeDetector
  alias Alternera.DataRedactor
  alias Alternera.HeaderUtils
  alias Alternera.LogSafe
  alias Alternera.Proxy.ExchangeBuffer
  alias Alternera.Proxy.Interceptors.PipelineHook
  alias Alternera.Proxy.Interceptors.TestHook
  alias Alternera.Proxy.RecordedClient
  alias Alternera.Proxy.RecordingRetry
  alias Alternera.Proxy.RecordingTasks
  alias Alternera.Proxy.RequestEnvironment
  alias Alternera.Proxy.Response
  alias Alternera.Proxy.RewrittenBodies
  alias Alternera.Proxy.Streaming.Termination
  alias Alternera.Proxy.TraceContext
  alias Alternera.Settings
  alias Alternera.Settings.Defaults

  # Ids, as the 16 bytes a schemaless insert takes.
  @uuid_columns ~w(tenant_id client_id executed_test_id test_execution_id
                   inbound_connection_id outbound_connection_id reverse_site_id
                   simulation_run_id usage_plan_id parent_exchange_id trace_id)a

  # Atoms in the attrs, text in the table.
  @atom_columns ~w(pipeline_evaluation_mode test_matching_mode request_storage_type
                   response_storage_type termination termination_phase
                   termination_reason)a

  @body_columns ~w(request_text_body request_binary_body response_text_body
                   response_binary_body)a

  # What a live row reads that its database row may leave out, as the column's
  # default has it. A failed exchange names no upstream protocol; one that is
  # nil in the row stays nil: no upstream was contacted.
  @left_out_of_row %{
    client_ip: nil,
    upstream_protocol: "HTTP/1.1",
    request_headers: %{},
    response_headers: %{},
    query_params: %{},
    request_content_type: nil,
    response_content_type: nil
  }

  @doc """
  Broadcast a request without inserting it into the database.
  Returns request data that will be needed when recording the response.

  ## Parameters
  - `original_body_size`: The actual body size in bytes (for streaming uploads).
    When nil, the body size is calculated from the body string.
  """
  def broadcast_request(
        request_data,
        url,
        user_id \\ nil,
        auth_info \\ %{},
        original_body_size \\ nil
      ) do
    # Measure URL parsing
    url_start = System.monotonic_time(:microsecond)
    {query_params, clean_url} = extract_query_params_and_clean_url(url)
    url_duration = System.monotonic_time(:microsecond) - url_start

    # Get tenant_id from auth_info for tenant-specific redaction
    tenant_id = Map.get(auth_info, :tenant_id)
    client = RecordedClient.fields(auth_info)

    # Measure header redaction
    header_redact_start = System.monotonic_time(:microsecond)
    redacted_headers = DataRedactor.redact_headers(request_data.headers, tenant_id)
    header_redact_duration = System.monotonic_time(:microsecond) - header_redact_start

    # Measure query param redaction
    query_redact_start = System.monotonic_time(:microsecond)
    redacted_query_params = DataRedactor.redact_query_params(query_params, tenant_id)
    query_redact_duration = System.monotonic_time(:microsecond) - query_redact_start

    # Generate the record ID upfront - used for both UI and database
    record_id = Uniq.UUID.uuid7()

    # Capture the request timestamp once and reuse it for both the broadcast
    # (pending row in LiveView) and the DB record. Using two separate
    # DateTime.utc_now() calls made the Timestamp column jump when the pending
    # row was replaced by the completed exchange.
    requested_at = DateTime.utc_now()

    # Prepare request data for broadcast (include headers and query_params for filtering)
    request_for_broadcast = %{
      id: record_id,
      method: request_data.method,
      url: clean_url,
      requested_at: requested_at,
      client_ip: request_data.client_ip,
      client_protocol: Map.get(request_data, :client_protocol, "HTTP/1.1"),
      # Include tenant_id for filtering support (needed by DataMasker)
      tenant_id: tenant_id,
      # Include redacted headers and query params for filter support in LiveView
      request_headers: redacted_headers,
      query_params: redacted_query_params,
      # Include request body preview for filtering pending requests
      request_body_preview: body_preview(request_data.body)
    }

    # Broadcast the request for real-time UI updates (tenant-specific)
    # Require tenant_id for proper isolation - crash if missing (indicates a bug)
    unless tenant_id do
      raise ArgumentError, "tenant_id is required for broadcasting requests"
    end

    # Build tenant-specific stream type
    tenant_id_str = Alternera.StreamTypes.normalize_tenant_id(tenant_id)
    stream_type = Alternera.StreamTypes.http_exchanges(tenant_id_str)

    Logger.debug("[HttpExchangeRecorder] Adding :new_request to StreamBuffer #{stream_type}")

    # Measure StreamBuffer.add_message
    stream_start = System.monotonic_time(:microsecond)

    Alternera.StreamBuffer.add_message(
      stream_type,
      {:new_request, request_for_broadcast},
      %{tenant_id: tenant_id_str}
    )

    stream_duration = System.monotonic_time(:microsecond) - stream_start

    # Emit granular telemetry for broadcast_request
    :telemetry.execute(
      [:alternera, :hot_path, :broadcast_request],
      %{
        url_parse: url_duration,
        header_redact: header_redact_duration,
        query_redact: query_redact_duration,
        stream_buffer: stream_duration,
        total: url_duration + header_redact_duration + query_redact_duration + stream_duration
      },
      %{tenant_id: tenant_id}
    )

    # Return the prepared request data for later use when recording the exchange
    %{
      record_id: record_id,
      method: request_data.method,
      url: clean_url,
      headers: redacted_headers,
      query_params: redacted_query_params,
      body: request_data.body,
      client_ip: request_data.client_ip,
      user_agent: get_header_value(redacted_headers, "User-Agent"),
      requested_at: requested_at,
      user_id: user_id,
      # user_id is actually the client_id from auth
      client_id: user_id,
      tenant_id: Map.get(auth_info, :tenant_id),
      auth_method: Map.get(auth_info, :method),
      auth_ip: Map.get(auth_info, :ip),
      # Who the client was (`Proxy.RecordedClient`).
      client_ref: client.client_ref,
      client_name: client.client_name,
      usage_plan_id: client.usage_plan_id,
      # Client protocol - defaults to HTTP/1.1, can be overridden by request_data
      client_protocol: Map.get(request_data, :client_protocol, "HTTP/1.1"),
      # Spy test info (if this request matched an spy test)
      spy_test_info: Map.get(request_data, :spy_test_info),
      # Pipelines tracking
      pipelines_applied: Map.get(request_data, :pipelines_applied, false),
      matching_pipelines: Map.get(request_data, :matching_pipelines, []),
      # Compiled pipelines tracking (passed from Pipelines.Evaluator)
      compiled_pipelines_version: Map.get(request_data, :compiled_pipelines_version),
      pipeline_evaluation_time_us: Map.get(request_data, :pipeline_evaluation_time_us),
      pipeline_evaluation_mode: Map.get(request_data, :pipeline_evaluation_mode),
      # The request's test decision window (feature 044)
      test_matching_time_us: Map.get(request_data, :test_matching_time_us),
      test_matching_mode: Map.get(request_data, :test_matching_mode),
      # Flag to control whether to save pipeline execution records
      record_execution: Map.get(request_data, :record_execution, false),
      # Original body size (for streaming uploads where body is a placeholder)
      original_body_size: original_body_size,
      # Connection tracking - passed explicitly via auth_info
      inbound_connection_id: Map.get(auth_info, :inbound_connection_id),
      # Request trailing headers (HTTP chunked or HTTP/2 trailing HEADERS)
      request_trailing_headers: Map.get(request_data, :request_trailers, [])
    }
  end

  @doc """
  Record a complete HTTP exchange (request + response) to the database.
  This is called when the response is received.

  If the request is part of a scenario (has ALTERNERA-SCENARIO-EXECUTION-ID header),
  recording is done synchronously so verification steps can find the execution.
  Otherwise, recording is async to not block the proxy response.
  """
  def record_exchange_async(prepared_request, response, response_time_us, retry_count \\ 0) do
    {prepared_request, response} = PipelineHook.unstamp_exchange(prepared_request, response)
    # Rate limit check is now done earlier in the request flow (before broadcast)
    # This function is only called when recording is allowed

    # Check if this is a scenario request - if so, record synchronously
    scenario_execution_id = scenario_execution_id(prepared_request)

    # Decided ONCE, here at the sync/async fork, and threaded down. Re-deriving
    # it further in would let a future change to this fork silently leave the
    # commit path believing it is on a Task when it is not.
    inline? = scenario_execution_id != nil

    record_fn = fn ->
      with_exchange_log_metadata(prepared_request[:record_id], prepared_request[:trace_id], fn ->
        try do
          record_exchange(prepared_request, response, response_time_us, retry_count, inline?)
        rescue
          error ->
            Logger.error("Error recording HTTP exchange: #{inspect(error)}")
            Logger.error("Stacktrace: #{LogSafe.stacktrace(__STACKTRACE__)}")
        end
      end)
    end

    # The buffer's watermark holds this process, the connection's, not the
    # recording task: a held task would hold its row's memory as the table
    # does (`ExchangeBuffer.hold_producer/1`). Shed (the database away and
    # the tenant's policy not to hold), the exchange goes unrecorded.
    case ExchangeBuffer.hold_producer(Map.get(prepared_request, :tenant_id)) do
      :shed ->
        :ok

      :ok ->
        if scenario_execution_id do
          # Scenario request - record synchronously so verify steps can find the execution
          record_fn.()
        else
          # Normal request - record async to not block proxy response
          RecordingTasks.start(record_fn)
        end
    end
  end

  @doc """
  Build the exchange view synchronously, then async-queue the DB commit.

  Used by the streaming `Recording.emit/2` path so the in-memory
  exchange map can be handed directly to `AutoMockCreator` without
  waiting on the async commit to land in the DB.

  Returns `{:ok, exchange_view}` on success, `{:error, reason}` on
  build failure. The `exchange_view` shape is identical to what
  `build_exchange_from_attrs/3` produces — same keys an `Ash.get(
  HttpExchange, _, ...)` row would carry after the recorder finished
  its work. With `view: :lazy` in `opts` it is a function that builds it:
  only a request that asks for a mock, a spy or a pipeline test needs one.

  The body-storage helpers short-circuit on prepared_request /
  response that already carry `body_storage: {:ok, _}` (the streaming
  path's `BodyTee` shape), so the synchronous phase is essentially a
  map-builder for that caller. Legacy callers should keep using
  `record_exchange_async/4`.
  """
  def build_and_record_async(
        prepared_request,
        response,
        response_time_us,
        retry_count \\ 0,
        opts \\ []
      ) do
    # Build the in-memory view synchronously, but ONLY from the raw
    # `prepared_request` + `response` fields — no `store_request_body`
    # / `store_response_body` calls on the caller's process. Those run
    # decompression, redaction, and `BodyStorage.store_body` (file I/O
    # for spilled bodies), which under sweep stress blocks the codec
    # process long enough to queue up subsequent requests on the same
    # codec — manifesting as 502s in unrelated tests because their
    # streams couldn't be served on time.
    #
    # The view we return is what `AutoMockCreator.create_*_from_view`
    # needs: request/response bodies inline as binaries, content-type
    # derived from headers, content-length-derived sizes. `storage_type`
    # is stamped `:inline_text`/`:inline_binary` to match the inline body
    # (file_path/is_truncated stay nil) — auto-mock UPDATE copies it into the
    # mock, and the mock-serve path (`TestExecutor.retrieve_response_body/1`)
    # keys on it; leaving it nil made updated mocks serve an EMPTY body.
    # The full storage+DB commit still runs in the async `commit_fn`
    # so the persisted `http_exchanges` row has correct storage metadata.
    # The secret references the steps stamped with the exchange's token are
    # kept as the settings write them (`Pipelines.WireSecrets`): the view,
    # the row and a mock made from them never hold the token. An exchange
    # whose metadata says no step left one is not searched for one.
    {prepared_request, response} = unstamp_exchange(prepared_request, response)
    record_id = prepared_request.record_id

    view = fn -> build_thin_view(prepared_request, response, response_time_us, retry_count) end
    view = if Keyword.get(opts, :view) == :lazy, do: view, else: view.()

    scenario_execution_id = scenario_execution_id(prepared_request)

    commit_fn = fn ->
      with_exchange_log_metadata(record_id, Map.get(prepared_request, :trace_id), fn ->
        try do
          tenant_id = prepared_request.tenant_id
          tenant = load_tenant_settings(tenant_id, prepared_request)

          request_storage = store_request_body(prepared_request, record_id, tenant_id, tenant)

          response_headers = stored_response_headers(response, redaction(prepared_request))

          response_storage =
            store_response_body(
              response,
              response_headers,
              record_id,
              tenant_id,
              prepared_request.url,
              tenant,
              redaction(prepared_request)
            )

          attrs =
            prepared_request
            |> build_exchange_attrs(
              request_storage,
              response,
              response_headers.redacted,
              response_storage,
              response_time_us,
              retry_count
            )
            |> Map.put(
              :rewritten_bodies,
              store_rewritten_bodies(prepared_request, record_id, tenant_id)
            )
            # Redacted by the caller (`Streaming.Recording`) like the
            # forwarded headers; nil unless a pipeline changed the head.
            |> Map.put(:original_request, Map.get(prepared_request, :original_request))
            |> Map.put(:original_response, Map.get(prepared_request, :original_response))
            # The forwarding headers a reverse site dropped from the
            # client's request, redacted by the caller; nil when none.
            |> Map.put(
              :dropped_request_headers,
              Map.get(prepared_request, :dropped_request_headers)
            )
            # Where a pipeline sent the request, nil unless that is not the
            # client's URL / Host (`Proxy.ForwardedTarget`).
            |> Map.put(:forwarded_url, Map.get(prepared_request, :forwarded_url))
            |> Map.put(:forwarded_host, Map.get(prepared_request, :forwarded_host))
            # "pipeline" when a pipeline answered the exchange itself.
            |> Map.put(:answered_by, Map.get(prepared_request, :answered_by))
            # What happened to the upstream, and whether On error ran
            # (`Streaming.Recording`).
            |> Map.put(:upstream, Map.get(prepared_request, :upstream))
            |> Map.put(:on_error, Map.get(prepared_request, :on_error))
            # The exchange whose pipeline's Request step made this call.
            |> Map.put(:parent_exchange_id, Map.get(prepared_request, :parent_exchange_id))
            # The trace, when it is not this exchange's own id
            # (`Proxy.TraceContext`); nil is left out of the insert.
            |> Map.put(:trace_id, Map.get(prepared_request, :trace_id))
            # The tenant's correlation header's value
            # (`Proxy.CorrelationHeader`), read by the caller; nil when none.
            |> Map.put(:correlation_id, Map.get(prepared_request, :correlation_id))
            # The simulation run it belongs to (`Proxy.Simulated`).
            |> Map.put(:simulation_run_id, Map.get(prepared_request, :simulation_run_id))

          now = DateTime.utc_now()
          db_record = attrs_to_db_record(attrs, record_id, now)

          route_exchange(db_record, record_id, now, prepared_request, attrs,
            inline?: scenario_execution_id != nil
          )
        rescue
          error ->
            Logger.error("Error committing HTTP exchange: #{inspect(error)}")
            Logger.error("Stacktrace: #{LogSafe.stacktrace(__STACKTRACE__)}")
        end
      end)
    end

    # The buffer's watermark holds this process, the connection's, before
    # the commit starts (`ExchangeBuffer.hold_producer/1`). Shed (the
    # database away and the tenant's policy not to hold), the view is
    # built and handed on but the exchange goes unrecorded.
    case ExchangeBuffer.hold_producer(Map.get(prepared_request, :tenant_id)) do
      :shed -> :ok
      :ok when scenario_execution_id != nil -> commit_fn.()
      :ok -> RecordingTasks.start(commit_fn)
    end

    {:ok, view}
  rescue
    error ->
      Logger.error("Failed to build HTTP exchange view: #{inspect(error)}")
      Logger.error("Stacktrace: #{LogSafe.stacktrace(__STACKTRACE__)}")
      {:error, error}
  end

  # Headers that held a token were redacted with it in them, so the mark that
  # they need no more redacting goes with it.
  defp unstamp_exchange(prepared_request, response) do
    {prepared_request, unstamped} = PipelineHook.unstamp_exchange(prepared_request, response)

    if unstamped.headers === response.headers,
      do: {prepared_request, unstamped},
      else:
        {prepared_request,
         %{unstamped | private: Map.delete(unstamped.private, :headers_redacted)}}
  end

  # Minimal exchange map shaped like `build_exchange_from_attrs/3`
  # would produce — enough for `AutoMockCreator.create_*_from_view`
  # consumers, none of the heavy storage work. Body content comes
  # straight from `prepared_request.body` / `response.body` (binaries
  # set by `BodyTee.to_recording_result/2` in the streaming `Recording`
  # path). Size comes from `original_body_size` if the caller stashed
  # it (the discard-tee shape).
  defp build_thin_view(prepared_request, response, response_time_us, _retry_count) do
    request_body = thin_body(prepared_request[:body])
    request_size = thin_body_size(prepared_request[:body], prepared_request[:original_body_size])
    {request_text, request_binary} = split_text_binary(request_body, prepared_request[:headers])

    response_body = thin_body(response.body)

    response_size =
      thin_body_size(response.body, get_in(response.private, [:original_body_size]))

    {response_text, response_binary} = split_text_binary(response_body, response.headers)

    private = Map.get(response, :private) || %{}

    %{
      id: prepared_request.record_id,
      tenant_id: prepared_request.tenant_id,
      method: prepared_request.method,
      url: prepared_request.url,
      request_headers: prepared_request.headers,
      dropped_request_headers: Map.get(prepared_request, :dropped_request_headers),
      query_params: prepared_request.query_params,
      client_ip: prepared_request.client_ip,
      user_agent: prepared_request.user_agent,
      requested_at: prepared_request.requested_at,
      auth_method: prepared_request.auth_method,
      auth_ip: prepared_request.auth_ip,
      client_protocol: Map.get(prepared_request, :client_protocol, "HTTP/1.1"),
      status_code: response.status,
      response_headers: response.headers,
      response_time_us: Map.get(prepared_request, :response_time_us, response_time_us),
      first_byte_response_time_us: Map.get(prepared_request, :first_byte_response_time_us),
      request_body_received_us: Map.get(prepared_request, :request_body_received_us),
      retry_count: 0,
      upstream_protocol: Map.get(private, :upstream_protocol, "HTTP/1.1"),
      protocol_negotiated: Map.get(private, :protocol_negotiated, false),
      alpn_protocol: Map.get(private, :alpn_protocol),
      http2_stream_id: Map.get(private, :http2_stream_id),
      http2_multiplexed: Map.get(private, :http2_multiplexed, false),
      outbound_connection_id: Map.get(private, :outbound_connection_id),
      # Feature 038 (same keys the full builder reads from `private`).
      termination: Map.get(private, :termination),
      termination_phase: Map.get(private, :termination_phase),
      termination_reason: Map.get(private, :termination_reason),
      response_delivered_bytes: Map.get(private, :response_delivered_bytes),
      response_advertised_bytes: Map.get(private, :response_advertised_bytes),
      inbound_connection_id: Map.get(prepared_request, :inbound_connection_id),
      # The trace when it is not this exchange's own id (`Proxy.TraceContext`).
      trace_id: Map.get(prepared_request, :trace_id),
      correlation_id: Map.get(prepared_request, :correlation_id),
      simulation_run_id: Map.get(prepared_request, :simulation_run_id),
      direction: Map.get(prepared_request, :direction, :forward),
      reverse_site_id: Map.get(prepared_request, :reverse_site_id),
      client_id: prepared_request.client_id,
      client_ref: Map.get(prepared_request, :client_ref),
      client_name: Map.get(prepared_request, :client_name),
      usage_plan_id: Map.get(prepared_request, :usage_plan_id),
      request_text_body: request_text,
      request_binary_body: request_binary,
      request_body_file_path: nil,
      request_content_type:
        HeaderUtils.get_header_case_insensitive(prepared_request.headers, "content-type"),
      request_body_size: request_size,
      request_storage_type: inline_storage_type(request_text, request_binary),
      request_is_truncated: Map.get(prepared_request, :body_truncated, false),
      request_body_decompressed: false,
      response_text_body: response_text,
      response_binary_body: response_binary,
      response_body_file_path: nil,
      response_content_type: extract_response_content_type(response.headers),
      response_body_size: response_size,
      response_storage_type: inline_storage_type(response_text, response_binary),
      # A truncated capture is exactly `inline_threshold` bytes, so no
      # consumer can tell from the body alone that it is a prefix. Surface it
      # — `AutoMockCreator` refuses to build a mock from a truncated body.
      response_is_truncated: Map.get(private, :body_truncated, false),
      # The streaming Recording path decompresses at capture and stashes the
      # fact on `private.body_decompressed`; surface it so view consumers
      # (chiefly AutoMockCreator) know the inline body is DECODED bytes and
      # can drop the now-stale content-encoding header from created mocks.
      response_body_decompressed: Map.get(private, :body_decompressed, false),
      test_executed: false,
      executed_test_id: nil,
      test_execution_id: nil,
      test_assertion_failed: false
    }
  end

  # The thin view stores bodies inline (no file staging). Stamp the storage
  # type to match the body present, so downstream consumers — chiefly mock
  # serving via `TestExecutor.retrieve_response_body/1`, which keys on it —
  # can locate the body. Leaving it `nil` made streaming/bridge-recorded
  # mocks serve an EMPTY body despite holding the bytes inline.
  defp inline_storage_type(text, binary) do
    cond do
      is_binary(text) and text != "" -> :inline_text
      is_binary(binary) and binary != "" -> :inline_binary
      true -> nil
    end
  end

  defp thin_body(nil), do: nil
  defp thin_body(<<>>), do: nil
  defp thin_body(body) when is_binary(body), do: body
  defp thin_body(_), do: nil

  defp thin_body_size(_body, original_size)
       when is_integer(original_size) and original_size > 0,
       do: original_size

  defp thin_body_size(body, _) when is_binary(body), do: byte_size(body)
  defp thin_body_size(_, _), do: 0

  # Naive text-vs-binary split for the thin view: if the content-type
  # header looks textual we route the body into `_text_body`; otherwise
  # into `_binary_body`. The full storage path in the async commit
  # runs the real `ContentTypeDetector` against the body bytes, so the
  # persisted row's classification is authoritative — this is only the
  # in-memory shape that `AutoMockCreator` reads to seed a new mock.
  defp split_text_binary(nil, _), do: {nil, nil}
  defp split_text_binary(<<>>, _), do: {nil, nil}

  defp split_text_binary(body, headers) when is_binary(body) do
    if text_content_type?(headers), do: {body, nil}, else: {nil, body}
  end

  defp text_content_type?(headers) when is_map(headers) do
    case HeaderUtils.get_header_case_insensitive(headers, "content-type") do
      ct when is_binary(ct) ->
        ct = HeaderUtils.lower_value(ct)

        String.starts_with?(ct, "text/") or
          :binary.match(
            ct,
            HeaderUtils.pattern(:text_media_words, ["json", "xml", "javascript", "urlencoded"])
          ) != :nomatch

      _ ->
        # Assume text when no content-type — auto-mock creation cases
        # typically deal with small text bodies; misclassifying binary
        # data as text only affects the in-memory view, the async
        # commit's `ContentTypeDetector` fixes the persisted row.
        true
    end
  end

  defp text_content_type?(_), do: true

  defp extract_response_content_type(headers) when is_map(headers) do
    HeaderUtils.get_header_case_insensitive(headers, "content-type")
  end

  defp extract_response_content_type(_), do: nil

  @doc """
  Record a failed exchange when the request fails without a proper HTTP response.
  """
  def record_failed_exchange_async(
        prepared_request,
        error_reason,
        response_time_us,
        status_code \\ 0,
        error_body \\ nil,
        content_type \\ "text/plain",
        opts \\ []
      ) do
    prepared_request = PipelineHook.unstamp_term(prepared_request)

    RecordingTasks.start(fn ->
      with_exchange_log_metadata(prepared_request[:record_id], prepared_request[:trace_id], fn ->
        try do
          record_failed_exchange(
            prepared_request,
            error_reason,
            response_time_us,
            status_code,
            error_body,
            content_type,
            opts
          )
        rescue
          error ->
            Logger.error("Error recording failed HTTP exchange: #{inspect(error)}")
        end
      end)
    end)
  end

  @doc """
  Creates a test execution from buffered test result data.
  Called by ExchangeBuffer after bulk insert completes.
  """
  def create_test_execution_from_result(nil), do: nil

  def create_test_execution_from_result(%{test_executed: false}), do: nil

  def create_test_execution_from_result(
        %{
          test_executed: true,
          spy_test_info: spy_test_info,
          headers: headers,
          exchange_id: exchange_id,
          tenant_id: tenant_id
        } = result
      ) do
    create_test_execution_for_assertion(
      with_execution_id(spy_test_info, result),
      exchange_id,
      tenant_id,
      headers,
      Map.get(result, :trace_id),
      Map.get(result, :redaction)
    )
  end

  def create_test_execution_from_result(_), do: nil

  # The id the buffer gave the execution (`ExchangeBuffer`).
  defp with_execution_id(%{} = info, %{test_execution_id: id}), do: Map.put(info, :record_id, id)
  defp with_execution_id(info, _result), do: info

  # Private functions

  # Scope `exch_id` and `trace_id` Logger metadata to `fun` so every log line
  # emitted while recording an exchange carries the id we persist as the DB
  # row `id` and the exchange's trace (`Proxy.TraceContext`: 32 hex, the
  # row's own id when it stores none), rendered via the formatter's keys.
  # Recording normally runs in a short-lived per-exchange Task, but a few
  # entry points also run synchronously on the caller's long-lived codec /
  # ExchangeBuffer process — restoring the prior values prevents a stale id
  # from bleeding into that process's later, unrelated log lines. A nil
  # `record_id` removes both keys rather than logging `exch_id=`.
  # Public for its test only.
  @doc false
  def with_exchange_log_metadata(record_id, trace_id, fun) do
    prev = Keyword.take(Logger.metadata(), [:exch_id, :trace_id])
    Logger.metadata(exch_id: record_id, trace_id: log_trace(record_id, trace_id))

    try do
      fun.()
    after
      Logger.metadata(exch_id: prev[:exch_id], trace_id: prev[:trace_id])
    end
  end

  defp log_trace(nil, _trace_id), do: nil
  defp log_trace(_record_id, trace_id) when is_binary(trace_id), do: TraceContext.to_hex(trace_id)
  defp log_trace(record_id, _trace_id), do: TraceContext.to_hex(record_id)

  defp record_exchange(prepared_request, response, response_time_us, retry_count, inline?) do
    record_id = prepared_request.record_id

    # Get tenant_id for redaction
    tenant_id = prepared_request.tenant_id

    # Load tenant settings for file storage domains
    tenant = load_tenant_settings(tenant_id, prepared_request)

    # Handle request body storage
    request_storage = store_request_body(prepared_request, record_id, tenant_id, tenant)

    # Handle response body storage
    response_headers = stored_response_headers(response, redaction(prepared_request))

    response_storage =
      store_response_body(
        response,
        response_headers,
        record_id,
        tenant_id,
        prepared_request.url,
        tenant,
        redaction(prepared_request)
      )

    # Build attributes for the exchange
    attrs =
      build_exchange_attrs(
        prepared_request,
        request_storage,
        response,
        response_headers.redacted,
        response_storage,
        response_time_us,
        retry_count
      )

    # Create the exchange record using TrafficRepo for async commit performance
    now = DateTime.utc_now()
    db_record = attrs_to_db_record(attrs, record_id, now)

    route_exchange(db_record, record_id, now, prepared_request, attrs, inline?: inline?)
  rescue
    error ->
      Logger.error("Failed to record HTTP exchange: #{inspect(error)}")
      Logger.error("Stacktrace: #{LogSafe.stacktrace(__STACKTRACE__)}")
      {:error, error}
  end

  # THE routing decision for every exchange row — completed, failed, or
  # thin-view — so the three commit paths cannot drift apart.
  #
  # The buffer is preferred but only when it can actually make the row durable:
  # `available?/0` checks the table AND a live flusher, and a parked row still
  # reports failure if the table vanishes underneath it. Either way the row
  # falls back to the direct insert rather than being dropped — the buffer is
  # the stronger never-drop path, not a licence to lose the row when it is
  # absent (docs/design/WS_RECORDER_DROP_RETHINK.md).
  #
  # Options: `:kind` labels the log line (a completed exchange and a failed one
  # persist and broadcast identically; the failure callers are on the CONNECT
  # path, where an upstream going down fails every CONNECT to that host at full
  # request rate, so those rows arrive as a burst at the moment the pool is
  # most contended — worth naming separately in the logs). `:inline?` says the
  # caller is a connection process, which forbids sleeping; see
  # `do_direct_insert/5`.
  defp route_exchange(db_record, record_id, now, prepared_request, attrs, opts) do
    # The environment the request ran in (`RequestEnvironment`), stamped
    # here so every row the three commit paths write carries it; the
    # execution rows copy it from the exchange.
    environment_id = environment_id(attrs, prepared_request)
    db_record = put_environment(db_record, environment_id)

    if exchange_buffer_enabled?() and ExchangeBuffer.available?() do
      case ExchangeBuffer.record_exchange_async(
             db_record,
             buffered_exchange(attrs, record_id, environment_id),
             build_buffer_opts(prepared_request, attrs)
           ) do
        :ok ->
          :ok

        :error ->
          insert_directly(
            db_record,
            record_id,
            now,
            environment_id,
            prepared_request,
            attrs,
            opts
          )
      end
    else
      insert_directly(db_record, record_id, now, environment_id, prepared_request, attrs, opts)
    end
  end

  defp insert_directly(db_record, record_id, now, environment_id, prepared_request, attrs, opts) do
    exchange =
      attrs
      |> build_exchange_from_attrs(record_id, now)
      |> Map.put(:environment_id, environment_id)

    broadcast_exchange = build_exchange_for_broadcast(exchange, attrs)
    do_direct_insert(db_record, exchange, broadcast_exchange, prepared_request, opts)
  end

  # What the buffer keeps of an exchange beside its row: who it is, for the
  # work after the insert, and what the row does not hold as the monitor
  # reads it (atoms, and what has no column). The rest of a live row is read
  # off the database row when somebody watches (`live_exchange/2`), so that
  # the table holds the headers once. Read strictly: both attrs builders
  # (`build_exchange_attrs/7`, `build_failed_exchange_attrs/6`) set every key
  # here, and a new one must, or its exchanges are logged and not recorded.
  defp buffered_exchange(attrs, record_id, environment_id) do
    %{
      id: record_id,
      tenant_id: attrs.tenant_id,
      environment_id: environment_id,
      requested_at: attrs.requested_at,
      responded_at: attrs.responded_at,
      status_code: attrs.status_code,
      response_time_us: attrs.response_time_us,
      client_ref: attrs.client_ref,
      client_name: attrs.client_name,
      usage_plan_id: attrs.usage_plan_id,
      direction: attrs.direction,
      termination: attrs.termination,
      termination_phase: attrs.termination_phase,
      termination_reason: attrs.termination_reason,
      request_storage_type: attrs.request_storage_type,
      response_storage_type: attrs.response_storage_type,
      pipeline_evaluation_mode: attrs.pipeline_evaluation_mode,
      test_matching_mode: attrs.test_matching_mode,
      pipelines_applied: attrs.pipelines_applied,
      test_executed: attrs.test_executed
    }
  end

  @doc """
  The live form of a buffered exchange: its database row with the ids as
  text, a preview of each body in place of the body, and what the buffer
  kept beside the row (`buffered_exchange/3`). Built by `ExchangeBuffer` once
  the row is durable, and only when somebody watches the tenant's stream.
  """
  @spec live_exchange(map(), map()) :: map()
  def live_exchange(db_record, buffered) do
    {bodies, row} = Map.split(db_record, @body_columns)

    row =
      Map.new(row, fn
        {key, <<_::128>> = id} when key in @uuid_columns -> {key, Ecto.UUID.load!(id)}
        {:applied_pipeline_ids, ids} -> {:applied_pipeline_ids, Enum.map(ids, &Ecto.UUID.load!/1)}
        other -> other
      end)

    # What the row's defaults left out of the row and a live row names.
    @left_out_of_row
    |> Map.merge(row)
    |> Map.put(:request_body_preview, body_preview(bodies[:request_text_body]))
    |> Map.put(:response_body_preview, body_preview(bodies[:response_text_body]))
    |> Map.merge(buffered)
  end

  # The codecs pass the environment the request ran in, which its pipelines
  # read their variables in; a path that does not is resolved here from
  # the row's client and site.
  defp environment_id(attrs, prepared_request) do
    case Map.fetch(prepared_request, :environment_id) do
      {:ok, environment_id} ->
        environment_id

      :error ->
        RequestEnvironment.resolve(Map.get(attrs, :client_id), Map.get(attrs, :reverse_site_id))
    end
  end

  defp put_environment(db_record, nil), do: db_record

  defp put_environment(db_record, environment_id),
    do: Map.put(db_record, :environment_id, Ecto.UUID.dump!(environment_id))

  # Direct insert path, used when the ExchangeBuffer cannot take the row. It
  # used to have only a `{1, _}` clause, so any failed insert raised
  # CaseClauseError into the caller's rescue and the row was lost with just a
  # log line (L1.6, docs/design/WS_RECORDER_DROP_RETHINK.md).
  #
  # The retry ladder is only free on the async commit Task. A scenario request
  # is recorded SYNCHRONOUSLY (record_exchange_async/4 — verify steps must find
  # the execution), so on that path this runs on the connection process and a
  # spent ladder would bill the client 1.6s of sleeps against a struggling
  # pool. `inline?: true` therefore attempts exactly once, the same rule
  # `TestExecutionRecorder.create/2` follows for the same callers.
  defp do_direct_insert(db_record, exchange, broadcast_exchange, prepared_request, opts) do
    # Always set explicitly, never left to insert_with_retry/3's default: at
    # this call site `backoffs: []` and "no ladder" must not look like the same
    # thing as omitting the key, which would silently mean the FULL ladder.
    backoffs =
      if Keyword.get(opts, :inline?, false), do: [], else: RecordingRetry.direct_backoffs_ms()

    case RecordingRetry.insert_with_retry("http_exchanges", [db_record], backoffs: backoffs) do
      # Any {:ok, _} means the row is in the table; insert_with_retry/3 counts a
      # conflict-skipped row as durable, so replaying a record_id is a no-op.
      {:ok, _count} ->
        handle_direct_insert_success(
          exchange,
          broadcast_exchange,
          prepared_request,
          exchange.tenant_id
        )

      {:error, class, error} ->
        RecordingRetry.log_lost_row(
          "[HttpExchangeRecorder]",
          "direct #{Keyword.get(opts, :kind, "exchange")} insert",
          class,
          error
        )
    end
  end

  # The scenario header is what makes recording synchronous (see
  # record_exchange_async/4), so it is also what forbids sleeping in the
  # commit that follows.
  defp scenario_execution_id(prepared_request) do
    headers = prepared_request[:headers] || %{}
    Map.get(headers, "ALTERNERA-SCENARIO-EXECUTION-ID")
  end

  # Post-insert side effects for a successful direct exchange insert: spy-test
  # execution, pipeline-execution persistence, and the body-stripped broadcast.
  defp handle_direct_insert_success(exchange, broadcast_exchange, prepared_request, tenant_id) do
    # Create test execution with exchange ID if this was a spy test
    if spy_test_info = prepared_request[:spy_test_info] do
      create_test_execution_for_assertion(
        spy_test_info,
        exchange.id,
        tenant_id,
        prepared_request[:headers] || %{},
        prepared_request[:trace_id],
        prepared_request[:redaction]
      )
    end

    # Save pipeline executions now that we have the exchange ID
    Logger.debug(
      "Checking matching_pipelines for PipelineExecution creation: #{inspect(prepared_request[:matching_pipelines])}"
    )

    # Only save pipeline executions if record_execution flag is set
    should_record = Map.get(prepared_request, :record_execution, false)

    if should_record && prepared_request[:matching_pipelines] &&
         prepared_request.matching_pipelines != [] do
      Logger.debug(
        "Creating PipelineExecution records for #{length(prepared_request.matching_pipelines)} rules"
      )

      # The prepared request came through `WireSecrets.unstamp_exchange/2`.
      PipelineHook.save_pipeline_executions(
        prepared_request.matching_pipelines,
        exchange.id,
        tenant_id,
        unstamped: true,
        redaction: Map.get(prepared_request, :redaction),
        outcome: PipelineHook.exchange_outcome(exchange)
      )
    else
      # Skip PipelineExecution creation when no rules matched or recording disabled
      :ok
    end

    # Broadcast the exchange without body fields (fetched on-demand when
    # expanded). Built by route_exchange/5 and threaded in, so the buffered
    # attempt and this fallback never build it twice for the same exchange.
    broadcast_complete_exchange(broadcast_exchange)
  end

  defp build_buffer_opts(prepared_request, _attrs) do
    opts = []

    # Add spy test info if present
    opts =
      if spy_test_info = prepared_request[:spy_test_info] do
        test_result = %{
          test_executed: true,
          spy_test_info: redact_spy_test_info(spy_test_info, prepared_request),
          headers: prepared_request[:headers] || %{},
          # For the test execution's log lines (`with_exchange_log_metadata/3`).
          trace_id: prepared_request[:trace_id],
          redaction: :applied
        }

        Keyword.put(opts, :test_result, test_result)
      else
        opts
      end

    # The applied pipelines' execution rows, when recording is enabled. Only
    # the rows (`Pipelines.Engine.execution_rows/1`): the buffer's table
    # copies these options in and out once per exchange, and an applied
    # pipeline carries its whole prepared definition, which the rows never
    # read.
    should_record = Map.get(prepared_request, :record_execution, false)

    opts =
      if should_record && prepared_request[:matching_pipelines] &&
           prepared_request.matching_pipelines != [] do
        # The prepared request came through `WireSecrets.unstamp_exchange/2`.
        case PipelineHook.execution_rows(prepared_request.matching_pipelines, unstamped: true) do
          [] ->
            opts

          rows ->
            opts
            |> Keyword.put(:matching_pipelines, rows)
            # The exchange's redaction scope, for the records the buffer
            # builds from the rows (`Pipelines.Engine.build_execution_records/4`).
            |> Keyword.put(:redaction, Map.get(prepared_request, :redaction))
        end
      else
        opts
      end

    opts
  end

  # A spy's execution is written in the buffer's process after the flush,
  # which must not run body patterns: what it stores is redacted here, by the
  # exchange's scope.
  defp redact_spy_test_info(spy_test_info, prepared_request) do
    spy_test_info
    |> Map.merge(%{
      tenant_id: prepared_request[:tenant_id],
      execution_type: :spy,
      redaction: prepared_request[:redaction]
    })
    |> TestHook.redact_execution()
    |> Map.drop([:tenant_id, :execution_type, :redaction])
  end

  defp build_exchange_for_broadcast(exchange, attrs) do
    # Remove full body fields from broadcast - they cause memory bloat (up to 64KB each).
    # Include small previews (1KB) for real-time body filtering.
    # Full body content is fetched on-demand when rows are expanded in the UI.
    #
    # This is also what the ExchangeBuffer is handed, for both reasons: it
    # broadcasts from this map after the flush (previews computed here are the
    # only ones it can report), and it parks the map in ETS until then — the
    # bytes it needs to insert already live in the db_record beside it, so
    # carrying them twice only doubled the queue's memory.
    body_fields_to_drop = [
      :request_text_body,
      :request_binary_body,
      :response_text_body,
      :response_binary_body
    ]

    exchange
    |> Map.drop(body_fields_to_drop)
    |> Map.put(:request_body_preview, body_preview(exchange[:request_text_body]))
    |> Map.put(:response_body_preview, body_preview(exchange[:response_text_body]))
    |> Map.put(:test_executed, Map.get(attrs, :test_executed, false))
    |> Map.put(:executed_test_id, Map.get(attrs, :executed_test_id))
  end

  # Default ON: the buffer is the stronger never-drop path (rows park in
  # crash-surviving ETS and retry across flushes, instead of being retried
  # inline by one task that holds the only copy). The direct path remains the
  # fallback when it is switched off — the test suite does, so recorder writes
  # stay on the caller's sandbox connection.
  defp exchange_buffer_enabled? do
    Application.get_env(:alternera, :exchange_buffer_enabled, true)
  end

  # `opts` (feature 038): `termination: {termination, reason}` and
  # `termination_phase:` — the legacy failure callers (`connect.ex`) say how the
  # exchange ended so a NULL termination always means "pre-feature row".
  defp record_failed_exchange(
         prepared_request,
         error_reason,
         response_time_us,
         status_code,
         error_body,
         content_type,
         opts
       ) do
    Logger.debug(
      "Recording failed exchange with status_code: #{status_code}, error_body: #{inspect(error_body)}"
    )

    record_id = prepared_request.record_id

    # Get tenant_id for redaction
    tenant_id = prepared_request.tenant_id

    # Load tenant settings for file storage domains
    tenant = load_tenant_settings(tenant_id, prepared_request)

    # Handle request body storage
    request_storage = store_request_body(prepared_request, record_id, tenant_id, tenant)

    # Use provided error body or generate default one
    final_error_body = error_body || format_error_body(error_reason)

    error_storage =
      store_error_body(
        final_error_body,
        record_id,
        content_type,
        tenant_id,
        prepared_request.url,
        tenant
      )

    # Build attributes for the failed exchange
    attrs =
      build_failed_exchange_attrs(
        prepared_request,
        request_storage,
        error_storage,
        response_time_us,
        status_code,
        opts
      )

    # Create the exchange record using TrafficRepo for async commit performance
    now = DateTime.utc_now()
    db_record = attrs_to_db_record(attrs, record_id, now)

    # Same routing as a successful exchange (record_exchange/4). Always reached
    # from record_failed_exchange_async/6's Task, so the ladder is free here.
    # inline?: false is explicit, not a default: this is only ever reached from
    # record_failed_exchange_async/6's Task. If failure recording is ever made
    # synchronous for scenario requests, this must change with it.
    route_exchange(db_record, record_id, now, prepared_request, attrs,
      kind: "failed-exchange",
      inline?: false
    )
  rescue
    error ->
      Logger.error("Failed to record failed HTTP exchange: #{inspect(error)}")
      {:error, error}
  end

  defp store_request_body(prepared_request, record_id, tenant_id, tenant) do
    # Mirror the response-side `body_storage` short-circuit (see
    # store_response_body/7). Byte-faithful paths build the
    # storage_result themselves via BodyTee — file spills are already on
    # disk at the canonical path, truncated inline bodies already carry
    # the is_truncated flag — so we use the prebuilt result verbatim
    # rather than rerunning BodyStorage.store_body/9 on a placeholder.
    case Map.get(prepared_request, :body_storage) do
      {:ok, %{realize_before_store: true} = storage_info} ->
        # 7.3: `Streaming.Recording` deferred a file-spilled body that needs
        # this pipeline (compressed / body redaction). We're in the async
        # commit task here — safe place for the blocking read the codec
        # process must not do. Load the staged bytes, drop the staging file
        # (store_body writes its own at the canonical path), run the full
        # pipeline.
        case realize_staged_body(storage_info) do
          {:ok, body} ->
            prepared_request
            |> Map.put(:body_storage, nil)
            |> Map.put(:body, body)
            |> put_truncated(storage_info, :body_truncated)
            |> store_request_body(record_id, tenant_id, tenant)

          :too_large ->
            store_large_staged_body(storage_info, redaction(prepared_request), :request)

          :capture_failed ->
            capture_failed_storage_result(storage_info[:size])
        end

      {:ok, storage_info} when is_map(storage_info) ->
        storage_info

      _ ->
        do_store_request_body(
          prepared_request[:body],
          prepared_request,
          record_id,
          tenant_id,
          tenant
        )
    end
  end

  # Streaming paths discard request bytes for inspection (`BodyTee.init(
  # on_overflow: :discard)`) and pass `body: <<>>` plus
  # `original_body_size: <real-byte-count>` on prepared_request. We have
  # no body to store, but we MUST preserve the original size on the
  # recording — otherwise `request_body_size` reads 0 even when the
  # client uploaded data.
  defp empty_storage_with_original_size(prepared_request) do
    case Map.get(prepared_request, :original_body_size) do
      size when is_integer(size) and size > 0 ->
        Map.put(create_empty_storage_result(), :size, size)

      _ ->
        create_empty_storage_result()
    end
  end

  defp do_store_request_body(nil, prepared_request, _record_id, _tenant_id, _tenant),
    do: empty_storage_with_original_size(prepared_request)

  defp do_store_request_body("", prepared_request, _record_id, _tenant_id, _tenant),
    do: empty_storage_with_original_size(prepared_request)

  defp do_store_request_body(body, prepared_request, record_id, tenant_id, tenant)
       when is_binary(body) do
    original_body_size = Map.get(prepared_request, :original_body_size)

    store_binary_request_body(
      body,
      original_body_size,
      prepared_request,
      record_id,
      tenant_id,
      tenant
    )
  end

  defp do_store_request_body(_, _prepared_request, _record_id, _tenant_id, _tenant),
    do: create_empty_storage_result()

  defp store_binary_request_body(
         body,
         original_body_size,
         prepared_request,
         record_id,
         tenant_id,
         tenant
       ) do
    redaction = redaction(prepared_request)
    # Looked up once: the decompression, the check below and the stored row
    # all read it (`BodyStorage.content_encoding/1`).
    encoding = BodyStorage.content_encoding(prepared_request.headers)

    {decompressed_body, was_decompressed} =
      decompress_body(body, encoding, tenant, redaction, :request)

    if withheld_compressed?(was_decompressed, encoding, redaction, :request) do
      capture_failed_storage_result(original_body_size)
    else
      redacted_body = DataRedactor.redact_body(decompressed_body, redaction, :request)

      content_type =
        ContentTypeDetector.detect_content_type(prepared_request.headers, redacted_body)

      case BodyStorage.store_body(
             redacted_body,
             content_type,
             "#{record_id}-request",
             tenant_id,
             encoding,
             prepared_request.url,
             tenant,
             was_decompressed,
             original_body_size,
             # Streaming `Recording` sets this when the bytes it handed us are a
             # PREFIX cut at the inline threshold. Without it the row claims a
             # complete body of `original_body_size`.
             Map.get(prepared_request, :body_truncated, false)
           ) do
        {:ok, result} ->
          result

        {:error, error} ->
          Logger.error("Failed to store request body for record #{record_id}: #{inspect(error)}")
          capture_failed_storage_result(original_body_size)
      end
    end
  end

  # Body patterns override `enable_response_decompression`: they match nothing
  # in compressed bytes, so a body under them is inflated either way.
  defp decompress_body(body, encoding, tenant, redaction, side) do
    BodyStorage.decompress_response_body(body, encoding,
      enable_decompression:
        get_decompression_enabled(tenant) or
          DataRedactor.Scope.active?(DataRedactor.scope(redaction), side)
    )
  end

  # Bytes still compressed here could not be inflated: a truncated prefix, a
  # body past the decode ceiling, a corrupt one or a coding we do not read.
  # Patterns match nothing in them while the values stay recoverable, so
  # under patterns they are not stored.
  defp withheld_compressed?(true, _encoding, _redaction, _side), do: false

  defp withheld_compressed?(false, encoding, redaction, side) do
    withheld? =
      BodyStorage.content_encoded?(encoding) and
        DataRedactor.Scope.active?(DataRedactor.scope(redaction), side)

    if withheld? do
      Logger.error(
        "[HttpExchangeRecorder] a compressed #{side} body could not be inflated for " <>
          "redaction — not keeping it, marking body capture_failed"
      )
    end

    withheld?
  end

  # The response headers as they are stored: each value a text (`set-cookie`
  # a list), and redacted. `normalized` is what they were before redaction,
  # which the body's coding is read from. Headers `Streaming.Recording`
  # redacted with the same scope are not gone through again.
  defp stored_response_headers(%{headers: headers} = response, redaction) do
    normalized = normalize_response_headers(headers)

    redacted =
      if get_in(response.private, [:headers_redacted]) == true,
        do: normalized,
        else: DataRedactor.redact_headers(normalized, redaction)

    %{normalized: normalized, redacted: redacted}
  end

  defp store_response_body(response, headers, record_id, tenant_id, url, tenant, redaction) do
    storage_context = %{
      record_id: record_id,
      tenant_id: tenant_id,
      redaction: redaction,
      url: url,
      tenant: tenant,
      headers: headers.redacted,
      normalized_headers: headers.normalized,
      # Streaming path stashes the original (wire) body size on
      # `response.private.original_body_size` so we can recover it
      # when `body: <<>>` (the discard-tee shape) — see
      # `empty_response_storage_with_original_size/1`.
      response_original_body_size: get_in(response.private, [:original_body_size]),
      # True when the streaming Recording path already decompressed the body at
      # capture (so the stored bytes are decoded). We must NOT re-decompress at
      # commit — the content-encoding header still says gzip. Mirrors the
      # collector's `was_decompressed` signal.
      response_body_decompressed: get_in(response.private, [:body_decompressed]) || false,
      # True when the streaming Recording path had to drop BodyTee's pre-baked
      # (truncated-inline) storage map to run redaction here — the bytes are a
      # prefix, and only this flag still says so.
      response_body_truncated: get_in(response.private, [:body_truncated]) || false
    }

    case Map.get(response, :body_storage) do
      {:ok, %{realize_before_store: true} = storage_info} ->
        # 7.3: deferred file-spilled response body (see the request-side
        # twin in store_request_body/4) — read it here in the async commit
        # task and run the regular decompression/redaction/storage pipeline.
        case realize_staged_body(storage_info) do
          {:ok, body} ->
            storage_context
            |> put_truncated(storage_info, :response_body_truncated)
            |> then(&store_regular_response_body(body, &1))

          :too_large ->
            store_large_staged_body(storage_info, redaction, :response)

          :capture_failed ->
            capture_failed_storage_result(storage_info[:size])
        end

      {:ok, storage_info} ->
        storage_info

      _ ->
        store_regular_response_body(response.body, storage_context)
    end
  end

  # A staged file the tee cut at the tenant's recording limit
  # (`is_truncated`) holds a prefix: the pipeline must keep saying so, since
  # the prefix may well fit the inline threshold or a file whole.
  defp put_truncated(map, %{is_truncated: true}, key), do: Map.put(map, key, true)
  defp put_truncated(map, _storage_info, _key), do: map

  # A staged file past the realization ceiling stays where it is, never read
  # whole: stored verbatim without body patterns for its side, otherwise
  # redacted in place. A compressed one cannot be: its bytes are not the
  # body's, and inflating it has no bound, so it is not kept. A body the
  # redactor could not finish is not kept either.
  defp store_large_staged_body(%{file_path: path} = storage_info, redaction, side) do
    storage = Map.delete(storage_info, :realize_before_store)

    case DataRedactor.Scope.body_patterns(DataRedactor.scope(redaction), side) do
      [] ->
        storage

      patterns ->
        if Compression.normalize_encoding(storage[:content_encoding]) == "identity" do
          redact_large_staged_body(storage, path, patterns)
        else
          Logger.error(
            "[HttpExchangeRecorder] a #{storage[:content_encoding]} body at #{path} is too " <>
              "large to inflate for redaction — not keeping it, marking body capture_failed"
          )

          delete_staged_body(path)
          capture_failed_storage_result(storage[:size])
        end
    end
  end

  defp redact_large_staged_body(storage, path, patterns) do
    case DataRedactor.StagedFile.redact(path, patterns) do
      # A truncated file's `size` is the whole body's, which redacting the
      # kept start does not change.
      {:ok, _size} when storage.is_truncated == true ->
        storage

      {:ok, size} ->
        %{storage | size: size}

      {:error, reason} ->
        Logger.error(
          "[HttpExchangeRecorder] failed to redact staged body #{path}: " <>
            "#{inspect(reason)} — marking body capture_failed"
        )

        capture_failed_storage_result(storage[:size])
    end
  end

  # 7.3: load the bytes of a body the streaming path staged to file and
  # deferred (`realize_before_store: true`), deleting the staging file —
  # the pipeline below writes its own file at the canonical path when the
  # body is large enough to spill again.
  defp realize_staged_body(%{storage_type: :file, file_path: path} = storage_info)
       when is_binary(path) do
    # Twin of Streaming.Recording's staged_too_large?/2: never read a staged
    # file past the realization ceiling back into memory — callers keep it
    # on disk instead (store_large_staged_body/3,
    # docs/design/WS_RECORDER_DROP_RETHINK.md audit). Prefer the recorded size, fall
    # back to stat.
    cap = Defaults.max_decompressed_body_bytes()

    # A truncated file holds less than `size` (the body's whole size), so
    # its own size decides.
    size =
      if storage_info[:is_truncated] == true,
        do: file_size(path),
        else: Map.get(storage_info, :size) || file_size(path)

    if is_integer(size) and size > cap do
      :too_large
    else
      result =
        case File.read(path) do
          {:ok, content} ->
            {:ok, content}

          {:error, reason} ->
            # The staged bytes are gone — mark the body capture_failed (L1.5)
            # so the lost body is distinguishable from a genuinely empty one.
            Logger.error(
              "[HttpExchangeRecorder] failed to read staged body #{path}: " <>
                "#{inspect(reason)} — marking body capture_failed"
            )

            :capture_failed
        end

      delete_staged_body(path)
      result
    end
  end

  defp realize_staged_body(%{content: content}) when is_binary(content), do: {:ok, content}
  defp realize_staged_body(_), do: :capture_failed

  defp delete_staged_body(path) do
    case BodyStorage.remove_counted(path) do
      :ok ->
        :ok

      {:error, reason} ->
        Logger.warning(
          "[HttpExchangeRecorder] failed to delete staged body #{path}: #{inspect(reason)}"
        )
    end
  end

  defp file_size(path) do
    case File.stat(path) do
      {:ok, %{size: size}} ->
        size

      {:error, reason} ->
        # nil skips the too-large cap check; the subsequent File.read of the
        # same path will surface the failure as :capture_failed.
        Logger.warning(
          "[HttpExchangeRecorder] failed to stat staged body #{path}: #{inspect(reason)}"
        )

        nil
    end
  end

  # Mirror of `empty_storage_with_original_size/1` for the request side.
  # Streaming paths discard response bytes via `BodyTee :discard`; the
  # `Streaming.Recording` codec stashes the real size on
  # `response.private.original_body_size` so we can recover it here
  # rather than recording 0.
  # An empty response body stores nothing, with the wire size and whether
  # the streaming path decoded the bytes that crossed (a deflate stream of
  # nothing is 8 bytes): `Proxy.RecordedBody` reads that as an empty body,
  # and bytes that crossed undecoded and were not kept as not recorded.
  defp empty_response_storage_with_original_size(storage_context) do
    decoded? = Map.get(storage_context, :response_body_decompressed) == true

    case Map.get(storage_context, :response_original_body_size) do
      size when is_integer(size) and size > 0 ->
        create_empty_storage_result()
        |> Map.put(:size, size)
        |> Map.put(:was_decompressed, decoded?)

      _ ->
        create_empty_storage_result()
    end
  end

  defp store_regular_response_body(nil, storage_context),
    do: empty_response_storage_with_original_size(storage_context)

  defp store_regular_response_body("", storage_context),
    do: empty_response_storage_with_original_size(storage_context)

  defp store_regular_response_body(body, storage_context) when is_binary(body) do
    # Prefer the wire size stashed by the streaming path on
    # `response.private.original_body_size`. The streaming substrate may
    # hand back a truncated inline body (the first 64 KB of a 1 MB
    # response) for redaction reprocessing — falling back to
    # `byte_size(body)` here would under-report `response_body_size` as
    # 65 536 instead of the true 1 048 576.
    original_body_size =
      case Map.get(storage_context, :response_original_body_size) do
        size when is_integer(size) and size > 0 -> size
        _ -> byte_size(body)
      end

    # Looked up once, as for the request body. The storage result's copy of
    # it is not written to the row (`convert_response_storage/1`), which
    # keeps the head itself, redacted as its rules say.
    encoding = BodyStorage.content_encoding(storage_context.normalized_headers)

    {decompressed_body, was_decompressed} =
      if storage_context.response_body_decompressed do
        # The streaming Recording path already decompressed at capture (the
        # stored bytes are decoded, even when truncated). Re-inflating here
        # would fail on the truncated prefix and fall back to raw — exactly the
        # bug we're fixing. Trust the flag and record was_decompressed: true.
        {body, true}
      else
        decompress_body(
          body,
          encoding,
          storage_context.tenant,
          storage_context.redaction,
          :response
        )
      end

    if withheld_compressed?(
         was_decompressed,
         encoding,
         storage_context.redaction,
         :response
       ) do
      capture_failed_storage_result(original_body_size)
    else
      redacted_body =
        DataRedactor.redact_body(decompressed_body, storage_context.redaction, :response)

      content_type =
        ContentTypeDetector.detect_content_type(storage_context.headers, redacted_body)

      case BodyStorage.store_body(
             redacted_body,
             content_type,
             "#{storage_context.record_id}-response",
             storage_context.tenant_id,
             encoding,
             storage_context.url,
             storage_context.tenant,
             was_decompressed,
             # Pass original compressed size for accurate reporting
             original_body_size,
             Map.get(storage_context, :response_body_truncated, false)
           ) do
        {:ok, result} ->
          result

        {:error, error} ->
          Logger.error(
            "Failed to store response body for record #{storage_context.record_id}: #{inspect(error)}"
          )

          capture_failed_storage_result(original_body_size)
      end
    end
  end

  defp store_regular_response_body(_, _storage_context), do: create_empty_storage_result()

  defp store_error_body(error_body, record_id, content_type, tenant_id, url, tenant) do
    case BodyStorage.store_body(
           error_body,
           content_type,
           "#{record_id}-response",
           tenant_id,
           nil,
           url,
           tenant,
           false
         ) do
      {:ok, result} ->
        Logger.debug("Error body storage result: #{inspect(result)}")
        result

      {:error, error} ->
        Logger.error("Failed to store error body for record #{record_id}: #{inspect(error)}")
        capture_failed_storage_result(byte_size(error_body))
    end
  end

  defp build_exchange_attrs(
         prepared_request,
         request_storage,
         response,
         redacted_response_headers,
         response_storage,
         response_time_us,
         retry_count
       ) do
    # What this exchange redacts
    redaction = redaction(prepared_request)

    # Extract protocol information from response
    protocol_info = extract_protocol_info(response)
    termination_info = extract_termination_info(response)

    %{
      # Request fields
      method: prepared_request.method,
      url: prepared_request.url,
      request_headers: prepared_request.headers,
      query_params: prepared_request.query_params,
      client_ip: prepared_request.client_ip,
      user_agent: prepared_request.user_agent,
      requested_at: prepared_request.requested_at,
      auth_method: stringify_auth_method(prepared_request.auth_method),
      auth_ip: prepared_request.auth_ip,
      # Protocol information
      client_protocol: Map.get(prepared_request, :client_protocol, "HTTP/1.1"),
      # Response fields
      status_code: response.status,
      response_headers: redacted_response_headers,
      response_time_us: Map.get(prepared_request, :response_time_us, response_time_us),
      first_byte_response_time_us: Map.get(prepared_request, :first_byte_response_time_us),
      request_body_received_us: Map.get(prepared_request, :request_body_received_us),
      retry_count: retry_count,
      responded_at: DateTime.utc_now(),
      # Common
      client_id: prepared_request.client_id,
      client_ref: Map.get(prepared_request, :client_ref),
      client_name: Map.get(prepared_request, :client_name),
      usage_plan_id: Map.get(prepared_request, :usage_plan_id),
      tenant_id: prepared_request.tenant_id,
      # Pipelines tracking
      pipelines_applied: Map.get(prepared_request, :pipelines_applied, false),
      applied_pipeline_ids:
        extract_pipeline_ids(Map.get(prepared_request, :matching_pipelines, [])),
      # The revision each of them ran at, the ones Call steps ran included.
      applied_pipeline_revisions:
        PipelineHook.applied_revisions(Map.get(prepared_request, :matching_pipelines, [])),
      # Compiled pipelines tracking
      compiled_pipelines_version: Map.get(prepared_request, :compiled_pipelines_version),
      pipeline_evaluation_time_us: Map.get(prepared_request, :pipeline_evaluation_time_us),
      pipeline_evaluation_mode: Map.get(prepared_request, :pipeline_evaluation_mode),
      # The request's test decision window; a request that never reached
      # test matching records nil / :skipped.
      test_matching_time_us: Map.get(prepared_request, :test_matching_time_us),
      test_matching_mode: Map.get(prepared_request, :test_matching_mode) || :skipped,
      # What the exchange's metadata says (`Proxy.ExchangeMetadata.facts/1`):
      # `%{}` when nothing it records happened.
      metadata: Map.get(prepared_request, :metadata) || %{},
      # Test execution tracking (for spy tests)
      test_executed: has_test_execution?(prepared_request),
      executed_test_id: get_executed_test_id(prepared_request),
      test_execution_id: get_test_execution_id(prepared_request),
      test_assertion_failed: get_test_assertion_failed(prepared_request),
      # Connection tracking (captured eagerly in broadcast_request)
      inbound_connection_id: Map.get(prepared_request, :inbound_connection_id),
      # The trace when it is not this exchange's own id (`Proxy.TraceContext`).
      trace_id: Map.get(prepared_request, :trace_id),
      # The correlation header's value (`Proxy.CorrelationHeader`).
      correlation_id: Map.get(prepared_request, :correlation_id),
      simulation_run_id: Map.get(prepared_request, :simulation_run_id),
      # Traffic direction (feature 026): reverse-ingress traffic threads
      # :reverse + the site id via prepared_request; legacy/forward
      # builders omit both keys and default to :forward / nil.
      direction: Map.get(prepared_request, :direction, :forward),
      reverse_site_id: Map.get(prepared_request, :reverse_site_id),
      # Trailing headers (redacted like regular headers)
      request_trailing_headers:
        DataRedactor.redact_headers(
          trailers_to_map(Map.get(prepared_request, :request_trailing_headers, [])),
          redaction
        ),
      response_trailing_headers:
        DataRedactor.redact_headers(
          trailers_to_map(Map.get(response, :trailers, [])),
          redaction
        )
    }
    |> Map.merge(protocol_info)
    |> Map.merge(termination_info)
    |> Map.merge(convert_request_storage(request_storage))
    |> Map.merge(convert_response_storage(response_storage))
  end

  defp build_failed_exchange_attrs(
         prepared_request,
         request_storage,
         error_storage,
         response_time_us,
         status_code,
         opts
       ) do
    %{
      # Request fields
      method: prepared_request.method,
      url: prepared_request.url,
      request_headers: prepared_request.headers,
      query_params: prepared_request.query_params,
      client_ip: prepared_request.client_ip,
      user_agent: prepared_request.user_agent,
      requested_at: prepared_request.requested_at,
      auth_method: stringify_auth_method(prepared_request.auth_method),
      auth_ip: prepared_request.auth_ip,
      # Protocol information
      client_protocol: Map.get(prepared_request, :client_protocol, "HTTP/1.1"),
      # Response fields (error)
      # Use provided status code (e.g., 502 for Bad Gateway)
      status_code: status_code,
      response_headers: %{"content-type" => error_storage[:content_type] || "text/plain"},
      response_time_us: Map.get(prepared_request, :response_time_us, response_time_us),
      first_byte_response_time_us: Map.get(prepared_request, :first_byte_response_time_us),
      request_body_received_us: Map.get(prepared_request, :request_body_received_us),
      retry_count: 0,
      responded_at: DateTime.utc_now(),
      # Common
      client_id: prepared_request.client_id,
      client_ref: Map.get(prepared_request, :client_ref),
      client_name: Map.get(prepared_request, :client_name),
      usage_plan_id: Map.get(prepared_request, :usage_plan_id),
      tenant_id: prepared_request.tenant_id,
      # Pipelines tracking
      pipelines_applied: Map.get(prepared_request, :pipelines_applied, false),
      applied_pipeline_ids:
        extract_pipeline_ids(Map.get(prepared_request, :matching_pipelines, [])),
      # The revision each of them ran at, the ones Call steps ran included.
      applied_pipeline_revisions:
        PipelineHook.applied_revisions(Map.get(prepared_request, :matching_pipelines, [])),
      # Compiled pipelines tracking
      compiled_pipelines_version: Map.get(prepared_request, :compiled_pipelines_version),
      pipeline_evaluation_time_us: Map.get(prepared_request, :pipeline_evaluation_time_us),
      pipeline_evaluation_mode: Map.get(prepared_request, :pipeline_evaluation_mode),
      # The request's test decision window; a request that never reached
      # test matching records nil / :skipped.
      test_matching_time_us: Map.get(prepared_request, :test_matching_time_us),
      test_matching_mode: Map.get(prepared_request, :test_matching_mode) || :skipped,
      # What the exchange's metadata says (`Proxy.ExchangeMetadata.facts/1`):
      # `%{}` when nothing it records happened.
      metadata: Map.get(prepared_request, :metadata) || %{},
      # Test execution tracking (for spy tests)
      test_executed: has_test_execution?(prepared_request),
      executed_test_id: get_executed_test_id(prepared_request),
      test_execution_id: get_test_execution_id(prepared_request),
      test_assertion_failed: get_test_assertion_failed(prepared_request),
      # Connection tracking (captured eagerly in broadcast_request)
      inbound_connection_id: Map.get(prepared_request, :inbound_connection_id),
      # The trace when it is not this exchange's own id (`Proxy.TraceContext`).
      trace_id: Map.get(prepared_request, :trace_id),
      # The correlation header's value (`Proxy.CorrelationHeader`).
      correlation_id: Map.get(prepared_request, :correlation_id),
      simulation_run_id: Map.get(prepared_request, :simulation_run_id),
      # Traffic direction (feature 026) — same threading as
      # build_exchange_attrs/6 so failure rows attribute reverse traffic.
      direction: Map.get(prepared_request, :direction, :forward),
      reverse_site_id: Map.get(prepared_request, :reverse_site_id)
    }
    |> Map.merge(termination_info_from_opts(opts))
    |> Map.merge(convert_request_storage(request_storage))
    |> Map.merge(convert_response_storage(error_storage))
  end

  # Feature 038 on the legacy failure path: the caller's termination (or
  # NULLs when it gave none — never a guessed termination).
  defp termination_info_from_opts(opts) do
    case Keyword.fetch(opts, :termination) do
      {:ok, term} ->
        {termination, reason} = Termination.classify(term)

        %{
          termination: termination,
          termination_phase: Keyword.get(opts, :termination_phase, :awaiting_response_head),
          termination_reason: reason,
          response_delivered_bytes: nil,
          response_advertised_bytes: nil
        }

      :error ->
        %{
          termination: nil,
          termination_phase: nil,
          termination_reason: nil,
          response_delivered_bytes: nil,
          response_advertised_bytes: nil
        }
    end
  end

  # Feature 038 on the streaming path: `Streaming.Recording` puts the five
  # fields on `response.private`. Absent keys (a builder that predates the
  # feature) record NULL, which every consumer reads as delivered.
  defp extract_termination_info(%Response{} = response) do
    private = Map.get(response, :private) || %{}

    %{
      termination: Map.get(private, :termination),
      termination_phase: Map.get(private, :termination_phase),
      termination_reason: Map.get(private, :termination_reason),
      response_delivered_bytes: Map.get(private, :response_delivered_bytes),
      response_advertised_bytes: Map.get(private, :response_advertised_bytes)
    }
  end

  defp convert_request_storage(storage_result) do
    # Handle both old format (text_body/binary_body) and new format (content field)
    # BodyStorage returns content in :content field for inline storage
    {text_body, binary_body} =
      case storage_result[:storage_type] do
        :inline_text -> {storage_result[:content], nil}
        :inline_binary -> {nil, storage_result[:content]}
        _ -> {storage_result[:text_body], storage_result[:binary_body]}
      end

    %{
      request_text_body: text_body,
      request_binary_body: binary_body,
      request_body_file_path: storage_result[:file_path],
      request_content_type: storage_result[:content_type],
      request_body_size: storage_result[:size] || 0,
      request_storage_type: storage_result[:storage_type],
      request_is_truncated: storage_result[:is_truncated] || false,
      request_body_decompressed: storage_result[:was_decompressed] || false
    }
  end

  defp convert_response_storage(storage_result) do
    # Handle both old format (text_body/binary_body) and new format (content field)
    # BodyStorage returns content in :content field for inline storage
    {text_body, binary_body} =
      case storage_result[:storage_type] do
        :inline_text -> {storage_result[:content], nil}
        :inline_binary -> {nil, storage_result[:content]}
        _ -> {storage_result[:text_body], storage_result[:binary_body]}
      end

    %{
      response_text_body: text_body,
      response_binary_body: binary_body,
      response_body_file_path: storage_result[:file_path],
      response_content_type: storage_result[:content_type],
      response_body_size: storage_result[:size] || 0,
      response_storage_type: storage_result[:storage_type],
      response_is_truncated: storage_result[:is_truncated] || false,
      response_body_decompressed: storage_result[:was_decompressed] || false
    }
  end

  defp create_empty_storage_result do
    %{
      text_body: nil,
      binary_body: nil,
      file_path: nil,
      content_type: nil,
      size: 0,
      storage_type: nil,
      is_truncated: false
    }
  end

  # L1.5 (docs/design/WS_RECORDER_DROP_RETHINK.md): a body whose bytes were LOST by
  # a storage failure must be distinguishable from a genuinely empty body —
  # `storage_type: :capture_failed` + `is_truncated: true` with the honest
  # original size. Never use plain create_empty_storage_result/0 on a
  # failure path.
  defp capture_failed_storage_result(size) do
    %{
      create_empty_storage_result()
      | size: size || 0,
        storage_type: :capture_failed,
        is_truncated: true
    }
  end

  defp normalize_response_headers(headers) when is_map(headers) do
    Map.new(headers, fn
      {key, values} when is_list(values) ->
        if HeaderUtils.lower?(to_string(key), "set-cookie") do
          # Set-Cookie must stay a list — each cookie is a separate header
          # (RFC 6265 §3; original key casing is preserved).
          {key, values}
        else
          # Other multi-value headers: join with comma (RFC 7230 §3.2.2)
          {key, Enum.join(values, ", ")}
        end

      {key, value} ->
        {key, to_string(value)}
    end)
  end

  defp normalize_response_headers(headers), do: headers

  # Convert a list of {key, value} trailer tuples to a map.
  # Duplicate keys are joined with ", " to match header map convention.
  # Made public for testing; not part of the public API.
  @doc false
  def trailers_to_map([]), do: %{}

  def trailers_to_map(trailers) when is_list(trailers) do
    Enum.reduce(trailers, %{}, fn {k, v}, acc ->
      k = to_string(k)

      case same_name_key(acc, k) do
        nil -> Map.put(acc, k, to_string(v))
        existing -> Map.update!(acc, existing, fn cur -> "#{cur}, #{v}" end)
      end
    end)
  end

  def trailers_to_map(_), do: %{}

  # The key of `map` that names the same field as `name`, or nil. The names
  # come in either case: the parse's lower-cased list, HTTP/2's, or a
  # pipeline answer's own. Compared size first, like `HeaderUtils.lower?/2`:
  # the same spelling is found as it is, and `name` is lower-cased once,
  # only when a key of its own size is there, so a list of distinct names
  # lower-cases nothing. A trailer section holds a handful of fields, so
  # the keys are searched rather than indexed.
  defp same_name_key(map, name) do
    if is_map_key(map, name) do
      name
    else
      size = byte_size(name)

      case Enum.filter(Map.keys(map), &(byte_size(&1) == size)) do
        [] ->
          nil

        same_size ->
          lower = HeaderUtils.entering_name(name)
          Enum.find(same_size, &HeaderUtils.lower?(&1, lower))
      end
    end
  end

  defp format_error_body(error_reason) do
    formatted_reason = format_error_reason(error_reason)

    """
    Bad Gateway

    The proxy server encountered an error while processing your request.

    #{formatted_reason}
    """
  end

  defp format_error_reason(reason) when is_binary(reason), do: reason
  defp format_error_reason(reason) when is_atom(reason), do: to_string(reason)
  defp format_error_reason(reason), do: inspect(reason)

  defp extract_query_params_and_clean_url(url) when is_binary(url) do
    case String.split(url, "?", parts: 2) do
      [clean_url, query_string] ->
        query_params =
          query_string
          |> URI.decode_query()
          |> Map.new(fn {k, v} -> {k, v} end)

        {query_params, clean_url}

      [clean_url] ->
        {%{}, clean_url}
    end
  end

  defp extract_query_params_and_clean_url(url), do: {%{}, to_string(url)}

  # Live-tail freshness gate (twin of ExchangeBuffer's — this is the DEFAULT
  # path when the exchange buffer is disabled): an exchange landing long
  # after it completed (retry backoff, commit-task lag) is recorded and
  # visible in history views, but not broadcast as news.
  defp broadcast_complete_exchange(exchange) do
    if Alternera.StreamBuffer.fresh?(
         Map.get(exchange, :responded_at) || Map.get(exchange, :requested_at)
       ) do
      do_broadcast_complete_exchange(exchange)
    else
      :ok
    end
  end

  defp do_broadcast_complete_exchange(exchange) do
    tenant_id = exchange.tenant_id

    unless tenant_id do
      raise ArgumentError, "tenant_id is required for broadcasting exchange responses"
    end

    tenant_id_str = Alternera.StreamTypes.normalize_tenant_id(tenant_id)
    stream_type = Alternera.StreamTypes.http_exchanges(tenant_id_str)

    Alternera.StreamBuffer.add_message(
      stream_type,
      {:new_exchange, exchange},
      %{tenant_id: tenant_id_str}
    )
  end

  defp body_preview(nil), do: nil

  # Handle deferred bodies (not yet read)
  defp body_preview({:deferred, _buffer}), do: "[Body pending - deferred read]"

  # Full body is fetched on-demand when rows are expanded
  defp body_preview(body) when is_binary(body) do
    # Read from persistent_term (seeded by HttpProxyServer.init) for zero-cost hot-path reads.
    # Falls back to Defaults when HttpProxyServer hasn't started yet (e.g. in tests).
    preview_size =
      :persistent_term.get(
        {__MODULE__, :body_preview_size},
        Defaults.body_preview_size()
      )

    # `BinarySlice.truncate/2` rather than `binary_part/3` (which, like
    # `String.slice/2`, is safe for non-UTF-8 binaries but returns a sub-binary
    # that keeps `body` alive). This preview is the value that OUTLIVES the
    # body: it parks in the `:exchange_buffer` ETS row and is then broadcast
    # into the monitor's stream, where it stays while the row is on screen.
    # Dropping the full body fields two functions up (`build_exchange_for_
    # broadcast/2`) bought nothing while a 1 KiB preview still pointed into the
    # 64 KiB — or, for a truncated body, the multi-megabyte — binary it was cut
    # from.
    BinarySlice.truncate(body, preview_size)
  end

  # Catch-all for unexpected body types
  defp body_preview(other), do: "[Unknown body type: #{inspect(other, limit: 50)}]"

  defp load_tenant_settings(nil, _prepared_request), do: nil

  # A matched Configuration step's `response_decompression`
  # (`Streaming.Recording` puts it on the prepared request) replaces the
  # tenant's `enable_response_decompression` for this exchange.
  defp load_tenant_settings(tenant_id, prepared_request) do
    settings = Settings.get_settings(tenant_id)

    case Map.get(prepared_request, :response_decompression) do
      enabled when is_boolean(enabled) ->
        Map.put(settings, :enable_response_decompression, enabled)

      _tenant_setting ->
        settings
    end
  end

  # What this exchange redacts: the scope `Streaming.Recording` built from
  # the tenant and the matched Configuration steps, or the tenant's alone
  # for a caller that built none.
  defp redaction(prepared_request),
    do: Map.get(prepared_request, :redaction) || prepared_request.tenant_id

  # Get decompression enabled setting from tenant settings
  defp get_decompression_enabled(nil), do: true

  defp get_decompression_enabled(tenant) when is_map(tenant) do
    Map.get(tenant, :enable_response_decompression, true)
  end

  # Extract pipeline IDs from the matching pipelines list
  defp extract_pipeline_ids(matching_pipelines) when is_list(matching_pipelines) do
    matching_pipelines
    |> Enum.map(fn pipeline ->
      pipeline_id = Map.get(pipeline, :id) || Map.get(pipeline, "id")

      if is_nil(pipeline_id) do
        Logger.warning("Pipeline without ID found: #{inspect(Map.keys(pipeline))}")
      end

      pipeline_id
    end)
    |> Enum.reject(&is_nil/1)
  end

  defp extract_pipeline_ids(_other) do
    []
  end

  # Same vocabulary as Streaming.Recording.stringify_auth_method/1 —
  # the column is varchar, so atom auth methods must not reach the insert.
  defp stringify_auth_method(nil), do: nil
  defp stringify_auth_method("unknown"), do: nil
  defp stringify_auth_method(value) when is_atom(value), do: Atom.to_string(value)
  defp stringify_auth_method(value) when is_binary(value), do: value
  defp stringify_auth_method(_), do: nil

  # Extract protocol information from response
  defp extract_protocol_info(%Response{} = response) do
    # Check if response has private data with protocol info.
    # Map.get/3 returns the stored nil when the struct field is unset,
    # so the default must come from || instead.
    private = Map.get(response, :private) || %{}

    # `upstream_protocol`: an ABSENT key means the legacy (H1-only) path
    # built this response, so HTTP/1.1 is the truth. A PRESENT nil is the
    # streaming codecs saying "no upstream was contacted" (mock-served,
    # refused) and must be stored as NULL — never coerced to HTTP/1.1 —
    # so the `none` protocol filter and Protocol Flow can tell a mock
    # from a real H1 fetch.
    %{
      upstream_protocol: Map.get(private, :upstream_protocol, "HTTP/1.1"),
      protocol_negotiated: Map.get(private, :protocol_negotiated) || false,
      alpn_protocol: Map.get(private, :alpn_protocol),
      http2_stream_id: Map.get(private, :http2_stream_id),
      http2_multiplexed: Map.get(private, :http2_multiplexed) || false,
      outbound_connection_id: Map.get(private, :outbound_connection_id)
    }
  end

  defp extract_protocol_info(_response) do
    # Fallback for other response types
    %{
      upstream_protocol: "HTTP/1.1",
      protocol_negotiated: false,
      alpn_protocol: nil,
      http2_stream_id: nil,
      http2_multiplexed: false,
      outbound_connection_id: nil
    }
  end

  # Helper to get header value from list of tuples
  defp get_header_value(headers, key) when is_list(headers) do
    case List.keyfind(headers, key, 0) do
      {^key, value} -> value
      nil -> nil
    end
  end

  defp get_header_value(_headers, _key), do: nil

  # Helper functions to extract test execution info from prepared_request.
  #
  # Two sources:
  #   * Spies — `spy_test_info` carries the matched test's id + assertion
  #     result (threaded by the spy-eval path).
  #   * Mocks — a direct `executed_test_id` is threaded by the mock-serve
  #     path (streaming H1/H2). Mocks have no `spy_test_info`, so without
  #     this a matched mock recorded `test_executed: false`.
  defp has_test_execution?(prepared_request) do
    if Map.get(prepared_request, :executed_test_id) != nil do
      true
    else
      case Map.get(prepared_request, :spy_test_info) do
        assert_info when is_map(assert_info) ->
          # A spy matched if we have spy_test_info with a test_id.
          # Don't require test_execution_id as it's created after exchange
          # recording.
          Map.get(assert_info, :test_id) != nil

        _ ->
          false
      end
    end
  end

  defp get_executed_test_id(prepared_request) do
    case Map.get(prepared_request, :executed_test_id) do
      nil ->
        case Map.get(prepared_request, :spy_test_info) do
          %{test_id: test_id} -> test_id
          _ -> nil
        end

      test_id ->
        test_id
    end
  end

  defp get_test_execution_id(prepared_request) do
    case Map.get(prepared_request, :spy_test_info) do
      %{test_execution_id: test_execution_id} ->
        test_execution_id

      _ ->
        Map.get(prepared_request, :test_execution_id)
    end
  end

  # A mock's request assertions arrive as a flag the mock-serve path threads
  # directly; a spy's result in `spy_test_info`. A spy watching a mock's
  # answer brings both, and either failing marks the exchange.
  defp get_test_assertion_failed(prepared_request) do
    spy_failed? = match?(%{assertion_status: :failure}, Map.get(prepared_request, :spy_test_info))
    spy_failed? or Map.get(prepared_request, :test_assertion_failed, false) == true
  end

  # Create test execution for spy tests after exchange is created
  defp create_test_execution_for_assertion(
         spy_test_info,
         exchange_id,
         tenant_id,
         headers,
         trace_id,
         redaction
       ) do
    # This can run in the ExchangeBuffer process (via
    # create_test_execution_from_result/1, after the bulk insert), not just the
    # per-exchange recording Task — scope+restore so exch_id doesn't leak into
    # the buffer's subsequent unrelated log lines.
    with_exchange_log_metadata(exchange_id, trace_id, fn ->
      do_create_test_execution_for_assertion(
        spy_test_info,
        exchange_id,
        tenant_id,
        headers,
        redaction
      )
    end)
  end

  defp test_execution_data(
         spy_test_info,
         exchange_id,
         tenant_id,
         headers,
         redaction
       ) do
    # Only create if we have assertion results (evaluation was done)
    has_results = Map.has_key?(spy_test_info, :assertion_status)
    test_id = spy_test_info[:test_id]

    # Extract scenario_execution_id from headers if present (for linking to scenario)
    scenario_execution_id = Map.get(headers, "ALTERNERA-SCENARIO-EXECUTION-ID")

    cond do
      not has_results ->
        Logger.info(
          "[HttpExchangeRecorder] No assertion results in spy_test_info, skipping execution creation"
        )

        nil

      is_nil(test_id) ->
        Logger.warning("[HttpExchangeRecorder] No test_id in spy_test_info")
        nil

      true ->
        execution_attrs = %{
          id: spy_test_info[:record_id],
          tenant_id: tenant_id,
          test_id: test_id,
          http_exchange_id: exchange_id,
          scenario_execution_id: scenario_execution_id,
          match_type: :conditions,
          # Which ENGINE matched (compiled vs interpreted) + the compiled
          # version, threaded from TestExecutor via spy_test_info. Stored in
          # this existing map attribute, so no migration.
          matched_conditions: TestHook.match_context_map(spy_test_info),
          execution_type: :spy,
          execution_result:
            if(spy_test_info[:assertion_status] == :success, do: :success, else: :failure),
          assertion_results: spy_test_info[:assertion_results],
          matching_duration_us: spy_test_info[:matching_duration_us] || 0,
          execution_duration_us: spy_test_info[:evaluation_duration] || 0,
          request_snapshot: spy_test_info[:request_snapshot],
          response_snapshot: spy_test_info[:response_snapshot] || %{},
          # The exchange's scope, so the execution loses what its row lost,
          # or `:applied` from the buffer (`redact_spy_test_info/2`).
          redaction: redaction
        }

        # Once, for the row and the broadcast.
        TestHook.redact_execution(execution_attrs)
    end
  end

  defp do_create_test_execution_for_assertion(info, exchange_id, tenant_id, headers, redaction) do
    with %{} = execution_data <-
           test_execution_data(info, exchange_id, tenant_id, headers, redaction) do
      # Reached from ExchangeBuffer's flush loop as well as from the async
      # recording task: `create_test_execution_from_result/1` runs in that
      # GenServer, not in its insert Task, so this must never sleep — a
      # retry here would stall the draining of every other buffered
      # exchange. create/2 attempts once by default.
      case TestHook.create_execution(execution_data) do
        {:ok, execution_id} ->
          Logger.info(
            "[HttpExchangeRecorder] Created test execution #{execution_id} for exchange #{exchange_id}"
          )

          # Broadcast to BOTH the tests-list badge and the live Executions
          # tab. This used to send only the PubSub badge message, so spy
          # executions never appeared in the Executions tab until a refresh.
          TestHook.broadcast_execution(execution_data, execution_id, tenant_id)

          execution_id

        {:error, error} ->
          Logger.error(
            "[HttpExchangeRecorder] Failed to create test execution: #{inspect(error)}"
          )

          nil
      end
    end
  end

  @doc """
  The `test_executions` row of a buffered test result and the redacted data it
  was made from, for an exchange that goes to disk (`RecordingSpool`). Nil
  when `create_test_execution_from_result/1` would save none.
  """
  @spec test_execution_record(map()) :: {map(), map()} | nil
  def test_execution_record(
        %{test_executed: true, spy_test_info: info, headers: headers} = result
      ) do
    with %{} = data <-
           test_execution_data(
             with_execution_id(info, result),
             result.exchange_id,
             result.tenant_id,
             headers,
             Map.get(result, :redaction)
           ),
         do: {TestHook.execution_record(data), data}
  end

  def test_execution_record(_result), do: nil

  @doc "Tells the tests list and the Executions tab of a row `test_execution_record/1` made."
  @spec broadcast_test_execution(map(), map()) :: term()
  def broadcast_test_execution(record, data),
    do: TestHook.broadcast_execution(data, Ecto.UUID.cast!(record.id), data.tenant_id)

  # The `http_exchanges` columns with a database default (`column_default`
  # in information_schema; a test keeps the list in step with the
  # migrations). A nil for one of them is sent as the NULL it is; a nil for
  # any other column is left out of the row, and the insert writes the
  # column's DEFAULT, which for those is NULL.
  @columns_with_default ~w(applied_pipeline_ids applied_pipeline_revisions client_protocol
                           created_at direction http2_multiplexed id metadata
                           protocol_negotiated query_params
                           request_body_decompressed request_body_size request_headers
                           request_is_truncated request_trailing_headers requested_at
                           response_body_decompressed response_body_size response_headers
                           response_is_truncated response_trailing_headers retry_count
                           test_assertion_failed upstream_protocol)a

  # The jsonb columns whose default is `'{}'`: an empty map is left out too.
  @empty_object_columns ~w(applied_pipeline_revisions metadata query_params request_headers
                           response_headers request_trailing_headers
                           response_trailing_headers)a

  # Keys the attrs (and so the live exchange maps the monitor renders before
  # any database read) carry, but that have no column: `HttpExchange`
  # computes them from `request_headers`, `applied_pipeline_ids` and
  # `executed_test_id`, which the row does store. `insert_all` raises on a
  # key that is not a column, so they are dropped from the row here.
  @derived_exchange_keys [:user_agent, :pipelines_applied, :test_executed]

  @doc false
  def columns_with_default, do: @columns_with_default

  # Convert attrs map to a database-ready record for TrafficRepo.insert_all:
  # ids dumped, atoms as text, and only the columns that carry a value
  # (`column/2`, in one pass). `insert_all` takes rows whose keys differ: a column
  # one row of the batch lacks gets DEFAULT there. Leaving out a typical
  # exchange's ~25 empty columns saved 29% of the reductions per row and as
  # much of the batch's wall time (2026-10-15, a recorded 100-row batch):
  # every bound column costs Ecto, Postgrex and the server a parameter.
  # Public for the recorder tests only.
  @doc false
  def attrs_to_db_record(attrs, record_id, now) do
    columns =
      :maps.fold(
        fn key, value, columns ->
          case column(key, value) do
            :default -> columns
            value -> [{key, value} | columns]
          end
        end,
        [],
        attrs
      )

    # NOT NULL columns a builder may leave out.
    columns =
      if is_map_key(attrs, :direction), do: columns, else: [{:direction, "forward"} | columns]

    columns =
      if is_map_key(attrs, :applied_pipeline_ids),
        do: columns,
        else: [{:applied_pipeline_ids, []} | columns]

    :maps.from_list([{:id, Ecto.UUID.dump!(record_id)}, {:created_at, now} | columns])
  end

  # One attribute as its column holds it, or `:default` to leave it out.
  defp column(key, _value) when key in @derived_exchange_keys, do: :default
  # The caller's id and time are the row's.
  defp column(key, _value) when key in [:id, :created_at], do: :default
  defp column(:direction, value), do: direction_to_string(value)
  defp column(:applied_pipeline_ids, value), do: dump_uuid_list(value)
  defp column(key, nil) when key in @columns_with_default, do: nil
  defp column(_key, nil), do: :default

  defp column(key, empty) when empty == %{} and key in @empty_object_columns,
    do: :default

  defp column(key, value) when key in @uuid_columns, do: Ecto.UUID.dump!(value)
  defp column(key, value) when key in @atom_columns, do: atom_to_string(value)
  defp column(_key, value), do: value

  # The bodies a pipeline rewrote (`prepared_request.rewritten_bodies`,
  # decoded), stored next to the originals (`RewrittenBodies.store/4`): a
  # body held in a file is renamed into place.
  defp store_rewritten_bodies(prepared_request, record_id, tenant_id) do
    case Map.get(prepared_request, :rewritten_bodies) do
      %{} = bodies when map_size(bodies) > 0 ->
        RewrittenBodies.store(bodies, record_id, tenant_id, prepared_request.url,
          redaction: redaction(prepared_request),
          large_body_recording: Map.get(prepared_request, :large_body_recording)
        )

      _ ->
        nil
    end
  end

  # `direction` column is NOT NULL text — map missing/nil to "forward",
  # atoms (:forward/:reverse from the streaming ctx) to their string form.
  defp direction_to_string(nil), do: "forward"
  defp direction_to_string(direction) when is_atom(direction), do: Atom.to_string(direction)
  defp direction_to_string(direction) when is_binary(direction), do: direction

  # Build an exchange map from attrs for downstream use (broadcasts, etc.)
  defp build_exchange_from_attrs(attrs, record_id, now) do
    attrs
    |> Map.put(:id, record_id)
    |> Map.put(:created_at, now)
    # Add default values for fields that might be missing
    |> Map.put_new(:request_text_body, nil)
    |> Map.put_new(:request_binary_body, nil)
    |> Map.put_new(:response_text_body, nil)
    |> Map.put_new(:response_binary_body, nil)
    |> Map.put_new(:request_body_file_path, nil)
    |> Map.put_new(:response_body_file_path, nil)
    |> Map.put_new(:request_content_type, nil)
    |> Map.put_new(:response_content_type, nil)
    |> Map.put_new(:request_body_size, 0)
    |> Map.put_new(:response_body_size, 0)
    |> Map.put_new(:request_storage_type, nil)
    |> Map.put_new(:response_storage_type, nil)
    |> Map.put_new(:request_is_truncated, false)
    |> Map.put_new(:response_is_truncated, false)
    |> Map.put_new(:request_body_decompressed, false)
    |> Map.put_new(:response_body_decompressed, false)
    |> Map.put_new(:upstream_protocol, "HTTP/1.1")
    |> Map.put_new(:protocol_negotiated, false)
    |> Map.put_new(:alpn_protocol, nil)
    |> Map.put_new(:http2_stream_id, nil)
    |> Map.put_new(:http2_multiplexed, false)
    |> Map.put_new(:test_assertion_failed, false)
    |> Map.put_new(:inbound_connection_id, nil)
    |> Map.put_new(:outbound_connection_id, nil)
    |> Map.put_new(:direction, :forward)
    |> Map.put_new(:reverse_site_id, nil)
    |> Map.put_new(:termination, nil)
    |> Map.put_new(:termination_phase, nil)
    |> Map.put_new(:termination_reason, nil)
    |> Map.put_new(:response_delivered_bytes, nil)
    |> Map.put_new(:response_advertised_bytes, nil)
  end

  defp dump_uuid(nil), do: nil
  defp dump_uuid(uuid) when is_binary(uuid), do: Ecto.UUID.dump!(uuid)

  defp dump_uuid_list(nil), do: []
  defp dump_uuid_list([]), do: []

  defp dump_uuid_list(uuids) when is_list(uuids) do
    Enum.map(uuids, &dump_uuid/1)
  end

  defp atom_to_string(atom) when is_atom(atom), do: Atom.to_string(atom)
  defp atom_to_string(str) when is_binary(str), do: str
end
