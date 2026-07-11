defmodule ReactiveProxy.StreamingBodyCollector do
  @moduledoc """
  Handles streaming collection of HTTP request/response bodies.

  Supports both chunked transfer encoding and regular content-length transfers.
  Dynamically switches between in-memory and file storage based on content size.

  File storage is organized by week for efficient partition-based cleanup:
  `{storage_dir}/{tenant_id}/http/{year}w{week}/{record_id}/body.{ext}`

  Thresholds are configured via proxy_defaults config (see `ReactiveProxy.Settings.Defaults`).
  """

  require Logger

  alias ReactiveProxy.Compression
  alias ReactiveProxy.Partition.Naming
  alias ReactiveProxy.Partition.Period
  alias ReactiveProxy.Settings.Defaults

  # Called once during start_collection/2 to populate the struct field.
  # Hot-path code reads collector.inline_threshold (cached in struct).
  defp inline_threshold,
    do: Defaults.body_inline_threshold_bytes()

  defp max_body_size(tenant_id),
    do: ReactiveProxy.Settings.get_storage_setting(tenant_id, :body_max_size_bytes)

  defstruct [
    :record_id,
    :tenant_id,
    :request_host,
    :save_large_payload_domains,
    :content_type,
    :content_encoding,
    :expected_size,
    :current_size,
    # Original wire size (compressed bytes before decompression)
    :original_size,
    :storage_mode,
    :buffer,
    :file_handle,
    :temp_file_path,
    :first_chunk_analyzed,
    :z_stream,
    :was_decompressed,
    # Timestamp for week-aligned storage path
    :requested_at,
    # Cached at creation time to avoid repeated ETS/Application.get_env lookups on every chunk
    :max_body_size,
    :inline_threshold,
    decompression_enabled: true,
    # Flag to track when collection was stopped at inline threshold
    truncated_at_inline_threshold: false
  ]

  @type t :: %__MODULE__{
          record_id: String.t(),
          tenant_id: String.t() | nil,
          request_host: String.t() | nil,
          save_large_payload_domains: list(String.t()),
          content_type: String.t() | nil,
          content_encoding: String.t() | nil,
          expected_size: non_neg_integer() | nil,
          current_size: non_neg_integer(),
          original_size: non_neg_integer(),
          storage_mode: :memory | :file,
          buffer: iodata() | nil,
          file_handle: File.io_device() | nil,
          temp_file_path: String.t() | nil,
          first_chunk_analyzed: boolean(),
          z_stream: {:brotli, reference()} | {:zstd, reference()} | reference() | nil,
          was_decompressed: boolean(),
          requested_at: DateTime.t() | nil,
          max_body_size: non_neg_integer(),
          inline_threshold: non_neg_integer(),
          decompression_enabled: boolean(),
          truncated_at_inline_threshold: boolean()
        }

  @doc """
  Starts a new streaming body collector.

  ## Options
  - `:content_length` - Expected content length if known
  - `:content_type` - Content type header value
  - `:content_encoding` - Content encoding (gzip, deflate, etc.) for streaming decompression
  - `:tenant_id` - Tenant ID for storage organization
  - `:request_host` - Host being requested
  - `:save_large_payload_domains` - List of domains allowed for large payload file storage
  - `:decompression_enabled` - Whether to decompress bodies (default: true)
  - `:requested_at` - Timestamp for week-aligned file storage (default: current time)
  """
  @spec start_collection(String.t(), keyword()) :: t()
  def start_collection(record_id, opts \\ []) do
    content_length = Keyword.get(opts, :content_length)
    content_type = Keyword.get(opts, :content_type)
    content_encoding = Keyword.get(opts, :content_encoding)
    tenant_id = Keyword.get(opts, :tenant_id)
    request_host = Keyword.get(opts, :request_host)
    save_large_payload_domains = Keyword.get(opts, :save_large_payload_domains, [])
    decompression_enabled = Keyword.get(opts, :decompression_enabled, true)
    requested_at = Keyword.get(opts, :requested_at, DateTime.utc_now())

    # Initialize zlib stream for gzip/deflate decompression only if enabled
    {z_stream, will_decompress} =
      if decompression_enabled do
        init_decompression_stream(content_encoding)
      else
        {nil, false}
      end

    # Always start in memory mode - we'll decide whether to switch to file later
    %__MODULE__{
      record_id: record_id,
      tenant_id: tenant_id,
      max_body_size: max_body_size(tenant_id),
      inline_threshold: inline_threshold(),
      request_host: request_host,
      save_large_payload_domains: save_large_payload_domains,
      content_type: content_type,
      content_encoding: content_encoding,
      expected_size: content_length,
      current_size: 0,
      original_size: 0,
      storage_mode: :memory,
      buffer: [],
      file_handle: nil,
      temp_file_path: nil,
      first_chunk_analyzed: false,
      z_stream: z_stream,
      was_decompressed: will_decompress,
      requested_at: requested_at,
      decompression_enabled: decompression_enabled
    }
  end

  # Initialize zlib decompression stream based on content encoding
  # Returns {z_stream | nil, will_decompress}
  #
  # The decompressed body is stored for database/search, while the original
  # compressed data is forwarded to the client. Recompression happens when
  # the response is retrieved from the capture agent for buffered responses.
  defp init_decompression_stream(nil), do: {nil, false}
  defp init_decompression_stream(""), do: {nil, false}
  defp init_decompression_stream("identity"), do: {nil, false}

  defp init_decompression_stream("gzip") do
    z = :zlib.open()
    # 31 = 15 (max window bits) + 16 (gzip format)
    :zlib.inflateInit(z, 31)
    {z, true}
  end

  defp init_decompression_stream("x-gzip") do
    # x-gzip is an alias for gzip
    init_decompression_stream("gzip")
  end

  defp init_decompression_stream("deflate") do
    z = :zlib.open()
    :zlib.inflateInit(z)
    {z, true}
  end

  defp init_decompression_stream("br") do
    case Compression.streaming_decompress_init("br") do
      {:ok, state} ->
        {state, true}

      {:error, error} ->
        Logger.warning(
          "[COLLECTOR] Failed to create brotli decompression context: #{inspect(error)}, storing raw data"
        )

        {nil, false}
    end
  end

  defp init_decompression_stream("zstd") do
    case Compression.streaming_decompress_init("zstd") do
      {:ok, state} ->
        {state, true}

      {:error, error} ->
        Logger.warning(
          "[COLLECTOR] Failed to create zstd decompression context: #{inspect(error)}, storing raw data"
        )

        {nil, false}
    end
  end

  defp init_decompression_stream(encoding) do
    Logger.debug(
      "[COLLECTOR] Unsupported content encoding for streaming decompression: #{encoding}"
    )

    {nil, false}
  end

  @doc """
  Updates the collector with content encoding and initializes decompression if needed.
  Call this when response headers become available (after collection started).
  Only initializes decompression if decompression_enabled is true.
  """
  @spec set_content_encoding(t(), String.t() | nil) :: t()
  def set_content_encoding(
        %__MODULE__{z_stream: nil, decompression_enabled: true} = collector,
        content_encoding
      ) do
    {z_stream, will_decompress} = init_decompression_stream(content_encoding)

    %{
      collector
      | content_encoding: content_encoding,
        z_stream: z_stream,
        was_decompressed: will_decompress
    }
  end

  def set_content_encoding(%__MODULE__{} = collector, content_encoding) do
    # Decompression disabled or already has a zlib stream, just set the encoding
    %{collector | content_encoding: content_encoding}
  end

  @doc """
  Adds a chunk of data to the collector.
  Automatically switches to file storage if size threshold is exceeded.
  If content-encoding is gzip/deflate, chunks are decompressed on the fly.

  Returns:
  - `{:ok, updated_collector}` - Chunk added successfully
  - `{:error, reason}` - Error occurred
  - `{:stop_collecting, reason, collector_with_partial_data}` - Collection stopped, returns collector with data collected so far
  """
  @spec add_chunk(t(), binary()) ::
          {:ok, t()} | {:error, term()} | {:stop_collecting, term(), t()}
  def add_chunk(%__MODULE__{} = collector, chunk) when is_binary(chunk) do
    # EARLY EXIT: If already truncated at inline threshold, skip all processing
    # This avoids O(n) overhead for large files where collection stopped early
    # For a 100MB file with 16KB chunks, this saves ~6300 unnecessary calls
    if collector.truncated_at_inline_threshold do
      # Still track original wire size for metrics
      new_original_size = collector.original_size + byte_size(chunk)
      {:ok, %{collector | original_size: new_original_size}}
    else
      add_chunk_internal(collector, chunk)
    end
  end

  defp add_chunk_internal(collector, chunk) do
    # Track original (wire) size BEFORE decompression
    original_chunk_size = byte_size(chunk)
    new_original_size = collector.original_size + original_chunk_size

    # Decompress chunk if we have a zlib stream
    {decompressed_chunk, collector} = maybe_decompress_chunk(collector, chunk)

    # Update original_size in collector
    collector = %{collector | original_size: new_original_size}

    chunk_size = byte_size(decompressed_chunk)
    new_total_size = collector.current_size + chunk_size

    # Check for maximum size limit - stop collecting but allow proxy to continue
    # 0 means no limit
    if collector.max_body_size > 0 and
         new_total_size > collector.max_body_size do
      Logger.info(
        "Body size #{new_total_size} exceeds limit #{collector.max_body_size}, stopping collection but continuing proxy"
      )

      {:stop_collecting, :size_limit_reached, collector}
    else
      # Analyze first chunk for content type detection if needed
      collector = maybe_analyze_first_chunk(collector, decompressed_chunk)

      # Add chunk using current storage mode
      case collector.storage_mode do
        :memory ->
          handle_memory_chunk(collector, decompressed_chunk, new_total_size)

        :file ->
          handle_file_chunk(collector, decompressed_chunk, new_total_size)
      end
    end
  end

  # Decompress chunk using zlib or brotli stream if available
  defp maybe_decompress_chunk(%{z_stream: nil} = collector, chunk) do
    {chunk, collector}
  end

  # Brotli and zstd decompression via Compression module streaming API
  defp maybe_decompress_chunk(%{z_stream: {encoding, _} = state} = collector, chunk)
       when encoding in [:brotli, :zstd] do
    case Compression.streaming_decompress_chunk(state, chunk) do
      {:ok, decompressed, new_state} ->
        {decompressed, %{collector | z_stream: new_state}}

      {:error, reason} ->
        Logger.warning(
          "[COLLECTOR] #{encoding} decompression failed: #{inspect(reason)}, storing raw data"
        )

        # Trade-off: chunks already written to buffer/file are in decompressed
        # form; this and subsequent chunks will be stored raw. The stored body
        # is a mix of decompressed and compressed data and is effectively
        # unusable. was_decompressed: false signals finalize not to re-encode,
        # but does not fully describe what happened. This is consistent with the
        # zlib error path — a mid-stream NIF failure is unrecoverable without
        # buffering the entire response.
        {chunk, %{collector | z_stream: nil, was_decompressed: false}}
    end
  end

  # zlib (gzip/deflate) decompression
  defp maybe_decompress_chunk(%{z_stream: z} = collector, chunk) do
    decompressed = :zlib.inflate(z, chunk)
    {IO.iodata_to_binary(decompressed), collector}
  rescue
    error ->
      Logger.warning("[COLLECTOR] Decompression failed: #{inspect(error)}, storing raw data")
      # Close the zlib stream and disable decompression for remaining chunks
      cleanup_decompression_stream(z)
      {chunk, %{collector | z_stream: nil, was_decompressed: false}}
  end

  @doc """
  Finalizes the collection and returns the storage result.
  Cleans up any temporary resources including zlib streams.
  """
  @spec finalize(t()) :: {:ok, ReactiveProxy.BodyStorage.storage_result()} | {:error, term()}
  def finalize(
        %__MODULE__{storage_mode: :memory, buffer: buffer, tenant_id: tenant_id} = collector
      ) do
    # Clean up zlib stream if present
    cleanup_decompression_stream(collector.z_stream)

    content = IO.iodata_to_binary(buffer)

    # CRITICAL: REDACT content before storing
    # This ensures truncated bodies (large payloads not saved to file) are redacted
    redacted_content = ReactiveProxy.DataRedactor.redact_body(content, tenant_id)

    content_type = collector.content_type || "application/octet-stream"

    # CRITICAL: Detect binary data BEFORE determining storage type
    # Binary data with null bytes CANNOT be stored as inline_text in PostgreSQL
    # Use redacted_content for detection since that's what we'll store
    storage_type =
      cond do
        # Binary data must use inline_binary (null bytes cannot be in text columns)
        String.contains?(redacted_content, <<0>>) ->
          :inline_binary

        # Text data that's printable can use inline_text
        String.printable?(redacted_content) ->
          :inline_text

        # Default to binary for safety (non-printable data)
        true ->
          :inline_binary
      end

    {is_truncated, size} = truncation_info(collector)

    Logger.debug(
      "[COLLECTOR] finalize: was_decompressed=#{inspect(collector.was_decompressed)}, " <>
        "content_encoding=#{inspect(collector.content_encoding)}, " <>
        "original_size=#{collector.original_size}, current_size=#{collector.current_size}"
    )

    {:ok,
     %{
       storage_type: storage_type,
       content: redacted_content,
       file_path: nil,
       content_type: content_type,
       size: size,
       is_truncated: is_truncated,
       was_decompressed: collector.was_decompressed == true,
       content_encoding: collector.content_encoding
     }}
  end

  def finalize(%__MODULE__{storage_mode: :file, temp_file_path: temp_path} = collector) do
    # Clean up zlib stream if present
    cleanup_decompression_stream(collector.z_stream)

    # PERFORMANCE: Don't read the file into memory and write it again
    # Instead, move the temp file directly to the final storage location
    with :ok <- close_file(collector),
         {:ok, final_path} <- move_to_final_storage(temp_path, collector) do
      content_type = collector.content_type || "application/octet-stream"

      {is_truncated, size} = truncation_info(collector)

      {:ok,
       %{
         storage_type: :file,
         content: nil,
         file_path: final_path,
         content_type: content_type,
         size: size,
         is_truncated: is_truncated,
         was_decompressed: collector.was_decompressed == true,
         content_encoding: collector.content_encoding
       }}
    else
      {:error, reason} ->
        # Clean up temp file on error
        if temp_path, do: File.rm(temp_path)
        {:error, reason}
    end
  end

  def finalize(%__MODULE__{} = collector) do
    # Clean up any resources
    cleanup_decompression_stream(collector.z_stream)
    close_file(collector)
    if collector.temp_file_path, do: File.rm(collector.temp_file_path)
    {:error, :invalid_state}
  end

  # Determines whether the body was truncated and the size to report.
  # CRITICAL: Compare original_size (wire bytes) with expected_size (Content-Length),
  # NOT current_size, which is decompressed bytes when was_decompressed=true.
  defp truncation_info(collector) do
    is_truncated =
      collector.truncated_at_inline_threshold or
        (collector.max_body_size > 0 and collector.current_size > collector.max_body_size) or
        (is_integer(collector.expected_size) and collector.expected_size > collector.original_size)

    # Use original_size (wire bytes). If truncated and we have expected_size
    # from Content-Length, use that as it represents the full wire size.
    size =
      if is_truncated and is_integer(collector.expected_size) do
        collector.expected_size
      else
        collector.original_size
      end

    {is_truncated, size}
  end

  @doc """
  Cancels the collection and cleans up resources.
  """
  @spec cancel(t()) :: :ok
  def cancel(%__MODULE__{} = collector) do
    cleanup_decompression_stream(collector.z_stream)
    close_file(collector)
    if collector.temp_file_path, do: File.rm(collector.temp_file_path)
    :ok
  end

  # Clean up decompression stream resources
  defp cleanup_decompression_stream(nil), do: :ok

  defp cleanup_decompression_stream({encoding, _} = state) when encoding in [:brotli, :zstd] do
    Compression.streaming_decompress_finish(state)
  end

  # zlib stream
  defp cleanup_decompression_stream(z) do
    :zlib.inflateEnd(z)
    :zlib.close(z)
  rescue
    _ -> :ok
  end

  # Private functions

  defp maybe_analyze_first_chunk(%{first_chunk_analyzed: true} = collector, _chunk) do
    collector
  end

  defp maybe_analyze_first_chunk(%{first_chunk_analyzed: false} = collector, chunk) do
    # Try to detect content type from first chunk if not provided
    content_type =
      collector.content_type ||
        detect_content_type_from_content(chunk)

    %{collector | content_type: content_type, first_chunk_analyzed: true}
  end

  # Check if host matches any configured domain for large payload file storage
  defp should_allow_file_storage?(collector) do
    case {collector.request_host, collector.save_large_payload_domains} do
      {_, []} ->
        # No domains configured, disallow file storage (truncate large payloads)
        # This takes precedence over request_host being nil
        false

      {nil, _domains} ->
        # No host information but domains are configured - allow file storage
        # This provides backward compatibility for cases where host isn't available
        true

      {host, domains} ->
        # Strip port from host if present (e.g., "httpbin.dev:443" -> "httpbin.dev")
        host_without_port =
          case String.split(host, ":", parts: 2) do
            [hostname, _port] -> hostname
            [hostname] -> hostname
          end

        # Check if host matches any configured domain
        Enum.any?(domains, fn domain ->
          String.ends_with?(host_without_port, domain) or host_without_port == domain
        end)
    end
  end

  defp handle_memory_chunk(collector, chunk, new_total_size) do
    if new_total_size > collector.inline_threshold do
      # Check if this host is allowed to use file storage
      if should_allow_file_storage?(collector) do
        # Switch to file storage (existing behavior for configured domains)
        case switch_to_file_storage(collector, chunk) do
          {:ok, new_collector} -> {:ok, %{new_collector | current_size: new_total_size}}
          {:error, reason} -> {:error, reason}
        end
      else
        # Stop collection at inline threshold for non-configured domains
        # CRITICAL: Capture up to exactly the threshold, then stop
        bytes_available = collector.inline_threshold - collector.current_size

        updated_collector =
          if bytes_available > 0 do
            # We can fit part (or all) of this chunk
            chunk_to_add =
              if byte_size(chunk) <= bytes_available do
                # Entire chunk fits
                chunk
              else
                # Take only what fits
                binary_part(chunk, 0, bytes_available)
              end

            new_buffer = [collector.buffer, chunk_to_add]
            actual_size = collector.current_size + byte_size(chunk_to_add)

            Logger.debug(
              "[COLLECTOR] Host #{collector.request_host} not in save_large_payload_to_file_domains, " <>
                "captured #{actual_size} bytes (up to inline threshold), stopping collection"
            )

            %{
              collector
              | buffer: new_buffer,
                current_size: actual_size,
                truncated_at_inline_threshold: true
            }
          else
            # Already at threshold from previous chunks
            Logger.debug(
              "[COLLECTOR] Host #{collector.request_host} not in save_large_payload_to_file_domains, " <>
                "already at #{collector.current_size} bytes (inline threshold), stopping collection"
            )

            %{collector | truncated_at_inline_threshold: true}
          end

        {:stop_collecting, :inline_threshold_reached, updated_collector}
      end
    else
      # Continue with memory storage
      new_buffer = [collector.buffer, chunk]
      {:ok, %{collector | buffer: new_buffer, current_size: new_total_size}}
    end
  end

  defp handle_file_chunk(collector, chunk, new_total_size) do
    # Write subsequent chunks without redaction for performance
    # The initial buffer (up to inline threshold) is already redacted when switching to file storage
    # Subsequent chunk-by-chunk redaction would miss boundary patterns anyway
    case ensure_file_open(collector) do
      {:ok, updated_collector} ->
        # IO.binwrite raises on device errors (it never returns an error tuple),
        # so convert back to a tagged error to keep body collection best-effort.
        try do
          :ok = IO.binwrite(updated_collector.file_handle, chunk)
          {:ok, %{updated_collector | current_size: new_total_size}}
        rescue
          e ->
            Logger.error(
              "Failed to write body chunk to #{updated_collector.temp_file_path}: #{inspect(e)}"
            )

            {:error, e}
        end

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp switch_to_file_storage(collector, current_chunk) do
    # Create temp file and write existing buffer + current chunk
    temp_path = generate_temp_file_path(collector.record_id)

    # Convert buffer to binary for redaction
    buffer_binary = IO.iodata_to_binary(collector.buffer)

    # REDACT the full buffer (up to inline threshold in memory) and current chunk
    # This ensures the initial portion is fully redacted with no boundary issues
    redacted_buffer = ReactiveProxy.DataRedactor.redact_body(buffer_binary, collector.tenant_id)
    redacted_chunk = ReactiveProxy.DataRedactor.redact_body(current_chunk, collector.tenant_id)

    # Use delayed_write to buffer writes for better performance
    # Buffer size: 64KB write buffer, flush after 2000ms if buffer not full
    case File.open(temp_path, [:write, :binary, {:delayed_write, 64 * 1024, 2000}]) do
      {:ok, file} ->
        # File opened successfully, now try to write redacted data.
        # IO.binwrite raises on device errors (it never returns an error tuple),
        # so rescue to close the file and clean up on write failure.
        try do
          :ok = IO.binwrite(file, redacted_buffer)
          :ok = IO.binwrite(file, redacted_chunk)

          {:ok,
           %{
             collector
             | storage_mode: :file,
               buffer: nil,
               file_handle: file,
               temp_file_path: temp_path
           }}
        rescue
          e ->
            Logger.error("Failed to write body buffer to #{temp_path}: #{inspect(e)}")
            File.close(file)
            File.rm(temp_path)
            {:error, e}
        end

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp ensure_file_open(%{file_handle: nil, temp_file_path: nil} = collector) do
    temp_path = generate_temp_file_path(collector.record_id)

    # Use delayed_write to buffer writes for better performance
    case File.open(temp_path, [:write, :binary, {:delayed_write, 64 * 1024, 2000}]) do
      {:ok, file} ->
        {:ok, %{collector | file_handle: file, temp_file_path: temp_path}}

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp ensure_file_open(%{file_handle: file} = collector) when is_pid(file) do
    {:ok, collector}
  end

  defp ensure_file_open(collector) do
    # File path exists but no handle, reopen
    # Use delayed_write to buffer writes for better performance
    case File.open(collector.temp_file_path, [:append, :binary, {:delayed_write, 64 * 1024, 2000}]) do
      {:ok, file} ->
        {:ok, %{collector | file_handle: file}}

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp close_file(%{file_handle: file}) when is_pid(file) do
    # Check if file handle process is still alive (can die during abrupt connection closures)
    if Process.alive?(file) do
      # CRITICAL: With :delayed_write, we MUST sync AND handle close errors
      # The buffer might not be flushed to disk yet, so we need to force it
      with :ok <- file_datasync(file),
           :ok <- File.close(file) do
        :ok
      else
        {:error, :terminated} ->
          # Expected during abrupt connection closures in load tests
          :ok

        {:error, reason} ->
          Logger.error("[COLLECTOR] Failed to close/sync file: #{inspect(reason)}")
          # Try to close anyway to cleanup the handle
          File.close(file)
          {:error, reason}
      end
    else
      # File handle process already terminated - nothing to close
      :ok
    end
  end

  defp close_file(_), do: :ok

  # Force delayed_write buffer to flush to disk
  defp file_datasync(file) do
    case :file.datasync(file) do
      :ok -> :ok
      {:error, reason} -> {:error, reason}
    end
  end

  defp generate_temp_file_path(record_id) do
    temp_dir = System.tmp_dir!()
    filename = "proxy_body_#{record_id}_#{System.unique_integer([:positive])}.tmp"
    Path.join(temp_dir, filename)
  end

  defp move_to_final_storage(temp_path, collector) do
    # Get storage directory from configuration
    storage_dir =
      Application.get_env(:reactive_proxy, :storage_paths, [])[:body_storage_dir] ||
        "priv/body_storage"

    # Build final path with week-aligned structure for partition-based cleanup:
    # {storage_dir}/{tenant_id}/http/{year}w{week}/{record_id}/body.{ext}
    base_path = build_week_aligned_storage_path(storage_dir, collector)

    # Determine file extension from content type
    extension = get_file_extension(collector.content_type)
    final_path = Path.join(base_path, "body.#{extension}")

    # Create directory structure
    with :ok <- File.mkdir_p(base_path),
         # Move temp file to final location (more efficient than copy+delete)
         :ok <- File.rename(temp_path, final_path) do
      {:ok, final_path}
    else
      {:error, :exdev} ->
        # Cross-device link error - need to copy+delete instead
        case File.copy(temp_path, final_path) do
          {:ok, _} ->
            # Copy succeeded - clean up temp file (non-critical if this fails)
            case File.rm(temp_path) do
              :ok ->
                :ok

              {:error, rm_reason} ->
                Logger.warning(
                  "Failed to remove temp file after cross-device copy #{temp_path}: #{inspect(rm_reason)}"
                )
            end

            {:ok, final_path}

          {:error, reason} ->
            {:error, reason}
        end

      {:error, reason} ->
        {:error, reason}
    end
  end

  # Build storage path with period-aligned directory structure
  # Path format: {storage_dir}/{tenant_id}/http/{period_suffix}/{record_id}
  defp build_week_aligned_storage_path(storage_dir, collector) do
    tenant_id = collector.tenant_id || "default"

    # Get date from requested_at timestamp
    requested_at = collector.requested_at || DateTime.utc_now()
    date = DateTime.to_date(requested_at)

    # Determine partition interval for this tenant
    interval = get_tenant_interval(tenant_id)
    period = Period.from_date(interval, date)

    # Build period-aligned path using Naming module
    period_path = Naming.storage_path(:http_exchanges, tenant_id, period)

    Path.join([storage_dir, period_path, collector.record_id])
  end

  defp get_tenant_interval("default"), do: :week

  defp get_tenant_interval(tenant_id) do
    case ReactiveProxy.Settings.get_tenant_setting(tenant_id, :partition_interval) do
      {:ok, interval} when interval in [:day, :week, :month] -> interval
      _ -> :week
    end
  end

  defp get_file_extension(nil), do: "bin"
  defp get_file_extension("application/json"), do: "json"
  defp get_file_extension("application/xml"), do: "xml"
  defp get_file_extension("text/xml"), do: "xml"
  defp get_file_extension("text/html"), do: "html"
  defp get_file_extension("text/plain"), do: "txt"
  defp get_file_extension("application/octet-stream"), do: "bin"
  defp get_file_extension("application/x-www-form-urlencoded"), do: "form"
  defp get_file_extension("image/" <> _), do: "img"
  defp get_file_extension("video/" <> _), do: "video"
  defp get_file_extension("audio/" <> _), do: "audio"
  defp get_file_extension(_), do: "bin"

  @magic_bytes [
    {<<0x89, 0x50, 0x4E, 0x47>>, "image/png"},
    {<<0xFF, 0xD8, 0xFF>>, "image/jpeg"},
    {"GIF8", "image/gif"},
    {"%PDF", "application/pdf"},
    {"PK", "application/zip"}
  ]

  defp detect_content_type_from_content(chunk) when is_binary(chunk) do
    detect_by_binary_signature(chunk) ||
      detect_by_text_structure(chunk) ||
      detect_by_content_characteristics(chunk)
  end

  defp detect_by_binary_signature(chunk) do
    Enum.find_value(@magic_bytes, fn {sig, content_type} ->
      if String.starts_with?(chunk, sig), do: content_type
    end)
  end

  defp detect_by_text_structure(chunk) do
    trimmed = String.trim_leading(chunk)

    cond do
      String.starts_with?(trimmed, "{") or String.starts_with?(trimmed, "[") ->
        "application/json"

      String.starts_with?(trimmed, "<?xml") or String.starts_with?(trimmed, "<") ->
        "application/xml"

      String.contains?(chunk, "=") and String.contains?(chunk, "&") ->
        "application/x-www-form-urlencoded"

      true ->
        nil
    end
  end

  defp detect_by_content_characteristics(chunk) do
    cond do
      String.contains?(chunk, <<0>>) -> "application/octet-stream"
      String.printable?(chunk) -> "text/plain"
      true -> "application/octet-stream"
    end
  end
end
