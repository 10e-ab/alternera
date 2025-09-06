defmodule ReactiveProxy.StreamingBodyCollector do
  @moduledoc """
  Handles streaming collection of HTTP request/response bodies.

  Supports both chunked transfer encoding and regular content-length transfers.
  Dynamically switches between in-memory and file storage based on content size.
  """

  require Logger

  # 64KB
  @inline_threshold 64 * 1024
  # 100MB max
  @max_body_size 100 * 1024 * 1024

  defstruct [
    :record_id,
    :tenant_id,
    :content_type,
    :expected_size,
    :current_size,
    :storage_mode,
    :buffer,
    :file_handle,
    :temp_file_path,
    :first_chunk_analyzed
  ]

  @type t :: %__MODULE__{
          record_id: String.t(),
          tenant_id: String.t() | nil,
          content_type: String.t() | nil,
          expected_size: non_neg_integer() | nil,
          current_size: non_neg_integer(),
          storage_mode: :memory | :file,
          buffer: iodata() | nil,
          file_handle: File.io_device() | nil,
          temp_file_path: String.t() | nil,
          first_chunk_analyzed: boolean()
        }

  @doc """
  Starts a new streaming body collector.

  ## Options
  - `:content_length` - Expected content length if known
  - `:content_type` - Content type header value
  - `:tenant_id` - Tenant ID for storage organization
  """
  @spec start_collection(String.t(), keyword()) :: t()
  def start_collection(record_id, opts \\ []) do
    content_length = Keyword.get(opts, :content_length)
    content_type = Keyword.get(opts, :content_type)
    tenant_id = Keyword.get(opts, :tenant_id)

    storage_mode =
      case content_length do
        size when is_integer(size) and size >= @inline_threshold -> :file
        _ -> :memory
      end

    %__MODULE__{
      record_id: record_id,
      tenant_id: tenant_id,
      content_type: content_type,
      expected_size: content_length,
      current_size: 0,
      storage_mode: storage_mode,
      buffer: [],
      file_handle: nil,
      temp_file_path: nil,
      first_chunk_analyzed: false
    }
  end

  @doc """
  Adds a chunk of data to the collector.
  Automatically switches to file storage if size threshold is exceeded.
  """
  @spec add_chunk(t(), binary()) :: {:ok, t()} | {:error, term()}
  def add_chunk(%__MODULE__{} = collector, chunk) when is_binary(chunk) do
    chunk_size = byte_size(chunk)
    new_total_size = collector.current_size + chunk_size

    # Check for maximum size limit
    if new_total_size > @max_body_size do
      {:error, :body_too_large}
    else
      # Analyze first chunk for content type detection if needed
      collector = maybe_analyze_first_chunk(collector, chunk)

      # Add chunk using current storage mode
      case collector.storage_mode do
        :memory ->
          handle_memory_chunk(collector, chunk, new_total_size)

        :file ->
          handle_file_chunk(collector, chunk, new_total_size)
      end
    end
  end

  @doc """
  Finalizes the collection and returns the storage result.
  Cleans up any temporary resources.
  """
  @spec finalize(t()) :: {:ok, ReactiveProxy.BodyStorage.storage_result()} | {:error, term()}
  def finalize(%__MODULE__{storage_mode: :memory, buffer: buffer} = collector) do
    content = IO.iodata_to_binary(buffer)
    content_type = collector.content_type || "application/octet-stream"

    # Use BodyStorage to determine final storage
    # Note: StreamingBodyCollector doesn't have URL information, so we pass "streaming"
    case ReactiveProxy.BodyStorage.store_body(
           content,
           content_type,
           collector.record_id,
           collector.tenant_id,
           # No headers available in streaming context
           %{},
           # Default URL for streaming context
           "streaming"
         ) do
      {:ok, result} -> {:ok, result}
      {:error, reason} -> {:error, reason}
    end
  end

  def finalize(%__MODULE__{storage_mode: :file, temp_file_path: temp_path} = collector) do
    with :ok <- close_file(collector),
         {:ok, content} <- File.read(temp_path) do
      content_type = collector.content_type || "application/octet-stream"

      # Store using BodyStorage (it will handle the final file placement)
      # Note: StreamingBodyCollector doesn't have URL information, so we pass "streaming"
      result =
        case ReactiveProxy.BodyStorage.store_body(
               content,
               content_type,
               collector.record_id,
               collector.tenant_id,
               # No headers available in streaming context
               %{},
               # Default URL for streaming context
               "streaming"
             ) do
          {:ok, storage_result} ->
            # Clean up temp file
            File.rm(temp_path)
            {:ok, storage_result}

          {:error, reason} ->
            # Clean up temp file on error
            File.rm(temp_path)
            {:error, reason}
        end

      result
    else
      {:error, reason} ->
        # Clean up temp file on error
        if temp_path, do: File.rm(temp_path)
        {:error, reason}
    end
  end

  def finalize(%__MODULE__{} = collector) do
    # Clean up any resources
    close_file(collector)
    if collector.temp_file_path, do: File.rm(collector.temp_file_path)
    {:error, :invalid_state}
  end

  @doc """
  Cancels the collection and cleans up resources.
  """
  @spec cancel(t()) :: :ok
  def cancel(%__MODULE__{} = collector) do
    close_file(collector)
    if collector.temp_file_path, do: File.rm(collector.temp_file_path)
    :ok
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

  defp handle_memory_chunk(collector, chunk, new_total_size) do
    if new_total_size >= @inline_threshold do
      # Switch to file storage
      case switch_to_file_storage(collector, chunk) do
        {:ok, new_collector} -> {:ok, %{new_collector | current_size: new_total_size}}
        {:error, reason} -> {:error, reason}
      end
    else
      # Continue with memory storage
      new_buffer = [collector.buffer, chunk]
      {:ok, %{collector | buffer: new_buffer, current_size: new_total_size}}
    end
  end

  defp handle_file_chunk(collector, chunk, new_total_size) do
    case ensure_file_open(collector) do
      {:ok, updated_collector} ->
        case IO.binwrite(updated_collector.file_handle, chunk) do
          :ok ->
            {:ok, %{updated_collector | current_size: new_total_size}}

          {:error, reason} ->
            {:error, reason}
        end

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp switch_to_file_storage(collector, current_chunk) do
    # Create temp file and write existing buffer + current chunk
    temp_path = generate_temp_file_path(collector.record_id)

    with {:ok, file} <- File.open(temp_path, [:write, :binary]),
         :ok <- IO.iodata_to_binary(collector.buffer) |> (&IO.binwrite(file, &1)).(),
         :ok <- IO.binwrite(file, current_chunk) do
      {:ok,
       %{
         collector
         | storage_mode: :file,
           buffer: nil,
           file_handle: file,
           temp_file_path: temp_path
       }}
    else
      {:error, reason} ->
        if temp_path, do: File.rm(temp_path)
        {:error, reason}
    end
  end

  defp ensure_file_open(%{file_handle: nil, temp_file_path: nil} = collector) do
    temp_path = generate_temp_file_path(collector.record_id)

    case File.open(temp_path, [:write, :binary]) do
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
    case File.open(collector.temp_file_path, [:append, :binary]) do
      {:ok, file} ->
        {:ok, %{collector | file_handle: file}}

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp close_file(%{file_handle: file}) when is_pid(file) do
    File.close(file)
  end

  defp close_file(_), do: :ok

  defp generate_temp_file_path(record_id) do
    temp_dir = System.tmp_dir!()
    filename = "proxy_body_#{record_id}_#{System.unique_integer([:positive])}.tmp"
    Path.join(temp_dir, filename)
  end

  defp detect_content_type_from_content(chunk) when is_binary(chunk) do
    cond do
      # JSON
      String.starts_with?(String.trim_leading(chunk), "{") or
          String.starts_with?(String.trim_leading(chunk), "[") ->
        "application/json"

      # XML
      String.starts_with?(String.trim_leading(chunk), "<?xml") or
          String.starts_with?(String.trim_leading(chunk), "<") ->
        "application/xml"

      # Form data
      String.contains?(chunk, "=") and String.contains?(chunk, "&") ->
        "application/x-www-form-urlencoded"

      # Binary signatures
      String.starts_with?(chunk, <<0x89, 0x50, 0x4E, 0x47>>) ->
        "image/png"

      String.starts_with?(chunk, <<0xFF, 0xD8, 0xFF>>) ->
        "image/jpeg"

      String.starts_with?(chunk, "GIF8") ->
        "image/gif"

      String.starts_with?(chunk, "%PDF") ->
        "application/pdf"

      String.starts_with?(chunk, "PK") ->
        "application/zip"

      # Check for null bytes (likely binary)
      String.contains?(chunk, <<0>>) ->
        "application/octet-stream"

      # Default to text if printable
      String.printable?(chunk) ->
        "text/plain"

      # Fall back to binary
      true ->
        "application/octet-stream"
    end
  end
end
