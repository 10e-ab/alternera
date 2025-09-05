defmodule ReactiveProxy.BodyStorage do
  @moduledoc """
  Handles storage and retrieval of request/response bodies.

  For small bodies (< 64KB), stores inline in the database.
  For large bodies (>= 64KB), stores on disk and saves file path in database.

  """

  require Logger

  # 64KB
  @inline_threshold 64 * 1024
  # 100MB max
  @max_body_size 100 * 1024 * 1024
  # Get storage directory from configuration
  defp storage_dir do
    Application.get_env(:reactive_proxy, :storage_paths, [])[:body_storage_dir] ||
      "priv/body_storage"
  end

  @type storage_type :: :inline_text | :inline_binary | :file
  @type storage_result :: %{
          storage_type: storage_type(),
          content: binary() | nil,
          file_path: String.t() | nil,
          content_type: String.t(),
          size: non_neg_integer(),
          is_truncated: boolean()
        }

  @doc """
  Stores body content, choosing appropriate storage method based on size and type.
  Tenant ID is required for proper folder organization.
  """
  @spec store_body(binary(), String.t(), String.t(), String.t() | nil) ::
          {:ok, storage_result()} | {:error, term()}
  def store_body(body, content_type, record_id, tenant_id) when is_binary(body) do
    store_body(body, content_type, record_id, tenant_id, %{})
  end

  @doc """
  Stores body content with optional headers to check for compression.
  Tenant ID is required for proper folder organization.
  """
  @spec store_body(binary(), String.t(), String.t(), String.t() | nil, map()) ::
          {:ok, storage_result()} | {:error, term()}
  def store_body(body, content_type, record_id, tenant_id, headers) when is_binary(body) do
    size = byte_size(body)

    cond do
      size > @max_body_size ->
        {:error, :body_too_large}

      size < @inline_threshold ->
        store_inline(body, content_type, size, headers)

      true ->
        store_to_file(body, content_type, record_id, tenant_id, size)
    end
  end

  @doc """
  Retrieves body content from either inline storage or disk file.
  """
  @spec retrieve_body(storage_result()) :: {:ok, binary()} | {:error, term()}
  def retrieve_body(%{storage_type: :inline_text, content: content}) when is_binary(content) do
    {:ok, content}
  end

  def retrieve_body(%{storage_type: :inline_binary, content: content}) when is_binary(content) do
    {:ok, content}
  end

  def retrieve_body(%{storage_type: :file, file_path: file_path}) when is_binary(file_path) do
    case File.read(file_path) do
      {:ok, content} -> {:ok, content}
      {:error, :enoent} -> {:error, :file_not_found}
      {:error, reason} -> {:error, reason}
    end
  end

  def retrieve_body(_), do: {:error, :invalid_storage_info}

  @doc """
  Deletes stored body content, cleaning up disk files if necessary.
  """
  @spec delete_body(storage_result()) :: :ok | {:error, term()}
  def delete_body(%{storage_type: :file, file_path: file_path}) when is_binary(file_path) do
    case File.rm(file_path) do
      :ok -> :ok
      # File already gone
      {:error, :enoent} -> :ok
      {:error, reason} -> {:error, reason}
    end
  end

  # Nothing to delete for inline storage
  def delete_body(_), do: :ok

  @doc """
  Checks if content appears to be binary based on content type and byte inspection.
  """
  @spec is_binary_content?(binary(), String.t()) :: boolean()
  def is_binary_content?(content, content_type) when is_binary(content) do
    cond do
      # Check text types first to handle application/x-www-form-urlencoded correctly
      text_content_type?(content_type) ->
        false

      binary_content_type?(content_type) ->
        true

      true ->
        # Fall back to byte inspection
        has_null_bytes?(content)
    end
  end

  @doc """
  Creates a preview of content for UI display (first 1KB for text, hex dump for binary).
  """
  @spec create_preview(binary(), String.t(), integer()) :: String.t()
  def create_preview(content, content_type, max_bytes \\ 1024) when is_binary(content) do
    preview_content =
      if byte_size(content) > max_bytes do
        binary_part(content, 0, max_bytes)
      else
        content
      end

    if is_binary_content?(preview_content, content_type) do
      create_hex_dump(preview_content)
    else
      case String.valid?(preview_content) do
        true -> preview_content
        false -> create_hex_dump(preview_content)
      end
    end
  end

  @doc """
  Ensures storage directory exists.
  """
  @spec ensure_storage_dir() :: :ok | {:error, term()}
  def ensure_storage_dir do
    File.mkdir_p(storage_dir())
  end

  @doc """
  Cleanup orphaned files that don't have corresponding database records.
  This should be called periodically as a maintenance task.
  """
  @spec cleanup_orphaned_files([String.t()]) :: {:ok, non_neg_integer()} | {:error, term()}
  def cleanup_orphaned_files(valid_file_paths) when is_list(valid_file_paths) do
    case File.ls(storage_dir()) do
      {:ok, files} ->
        valid_files = MapSet.new(valid_file_paths, &Path.basename/1)

        orphaned_count =
          files
          |> Enum.reject(&MapSet.member?(valid_files, &1))
          |> Enum.map(&Path.join(storage_dir(), &1))
          |> Enum.map(&File.rm/1)
          |> Enum.count(&match?(:ok, &1))

        {:ok, orphaned_count}

      {:error, reason} ->
        {:error, reason}
    end
  end

  @doc """
  Cleanup all files for a specific tenant.
  This removes all stored body files for the given tenant ID.
  Returns the number of files deleted.
  """
  @spec cleanup_tenant_files(String.t()) :: {:ok, non_neg_integer()} | {:error, term()}
  def cleanup_tenant_files(tenant_id) when is_binary(tenant_id) do
    tenant_folder = "tenant_#{tenant_id}"
    tenant_path = Path.join(storage_dir(), tenant_folder)

    case File.rm_rf(tenant_path) do
      {:ok, files_and_dirs} ->
        # Count only files, not directories
        file_count =
          files_and_dirs
          |> Enum.filter(&(Path.extname(&1) == ".bin"))
          |> length()

        Logger.info("Cleaned up #{file_count} files for tenant #{tenant_id}")
        {:ok, file_count}

      {:error, reason, _file} ->
        Logger.error("Failed to cleanup tenant files: #{inspect(reason)}")
        {:error, reason}
    end
  end

  @doc """
  Get storage statistics for a specific tenant.
  Returns the number of files and total size in bytes.
  """
  @spec get_tenant_storage_stats(String.t()) :: {:ok, map()} | {:error, term()}
  def get_tenant_storage_stats(tenant_id) when is_binary(tenant_id) do
    tenant_folder = "tenant_#{tenant_id}"
    tenant_path = Path.join(storage_dir(), tenant_folder)

    case File.exists?(tenant_path) do
      false ->
        {:ok, %{file_count: 0, total_size_bytes: 0, total_size_mb: 0}}

      true ->
        stats = collect_directory_stats(tenant_path)
        {:ok, stats}
    end
  end

  defp collect_directory_stats(path) do
    case File.ls(path) do
      {:ok, entries} ->
        entries
        |> Enum.reduce(%{file_count: 0, total_size_bytes: 0}, fn entry, acc ->
          full_path = Path.join(path, entry)

          case File.stat(full_path) do
            {:ok, %File.Stat{type: :regular, size: size}} ->
              %{
                file_count: acc.file_count + 1,
                total_size_bytes: acc.total_size_bytes + size
              }

            {:ok, %File.Stat{type: :directory}} ->
              sub_stats = collect_directory_stats(full_path)

              %{
                file_count: acc.file_count + sub_stats.file_count,
                total_size_bytes: acc.total_size_bytes + sub_stats.total_size_bytes
              }

            _ ->
              acc
          end
        end)
        |> then(fn stats ->
          Map.put(
            stats,
            :total_size_mb,
            Float.round(Map.get(stats, :total_size_bytes, 0) / 1_048_576, 2)
          )
        end)

      {:error, _} ->
        %{file_count: 0, total_size_bytes: 0, total_size_mb: 0}
    end
  end

  # Private functions

  defp store_inline(body, content_type, size, headers) do
    # Check if content is compressed (gzip, deflate, br, etc.)
    is_compressed = is_compressed_content?(headers)

    storage_type =
      cond do
        # Always treat compressed content as binary
        is_compressed ->
          :inline_binary

        # Check if it's binary content by type or content inspection
        is_binary_content?(body, content_type) ->
          :inline_binary

        # Also check if the content isn't valid UTF-8 (would cause database errors)
        not String.valid?(body) ->
          :inline_binary

        true ->
          :inline_text
      end

    # Check if content would be truncated for UI display
    # For text content, we show up to 64KB inline (same as inline storage threshold)
    # For binary content, we limit to 4KB since hex display takes more space
    is_truncated =
      case storage_type do
        # Show all inline text content (up to 64KB inline threshold)
        :inline_text -> false
        # 4KB limit for binary hex display
        :inline_binary -> size > 4 * 1024
      end

    result = %{
      storage_type: storage_type,
      content: body,
      file_path: nil,
      content_type: content_type,
      size: size,
      is_truncated: is_truncated
    }

    {:ok, result}
  end

  defp store_to_file(body, content_type, record_id, tenant_id, size) do
    with :ok <- ensure_storage_dir(),
         file_path <- generate_file_path(record_id, tenant_id),
         :ok <- File.write(file_path, body) do
      # File-stored content is always considered truncated for UI display purposes
      # since we only show a preview of large files in the interface
      result = %{
        storage_type: :file,
        content: nil,
        file_path: file_path,
        content_type: content_type,
        size: size,
        is_truncated: true
      }

      {:ok, result}
    else
      {:error, reason} -> {:error, reason}
    end
  end

  defp generate_file_path(record_id, tenant_id) do
    # Create tenant-based directory structure with date subdirectories
    date = Date.utc_today()
    year = to_string(date.year)
    month = date.month |> to_string() |> String.pad_leading(2, "0")
    day = date.day |> to_string() |> String.pad_leading(2, "0")

    # Organize by tenant first, then date
    # If no tenant_id, use "no_tenant" folder
    # Convert binary UUID to string if necessary
    tenant_folder =
      case tenant_id do
        nil -> "no_tenant"
        <<_::128>> = uuid -> "tenant_#{Ecto.UUID.cast!(uuid)}"
        id when is_binary(id) -> "tenant_#{id}"
        _ -> "no_tenant"
      end

    dir = Path.join([storage_dir(), tenant_folder, year, month, day])

    # Create directory with better error handling
    case File.mkdir_p(dir) do
      :ok ->
        :ok

      {:error, reason} ->
        Logger.error("Failed to create directory #{dir}: #{inspect(reason)}")
        # Try to create parent directories one by one
        storage_base = storage_dir()
        tenant_dir = Path.join(storage_base, tenant_folder)
        year_dir = Path.join(tenant_dir, year)
        month_dir = Path.join(year_dir, month)

        with :ok <- File.mkdir_p(storage_base),
             :ok <- File.mkdir_p(tenant_dir),
             :ok <- File.mkdir_p(year_dir),
             :ok <- File.mkdir_p(month_dir),
             :ok <- File.mkdir_p(dir) do
          :ok
        else
          {:error, err} ->
            Logger.error("Failed to create storage directory structure: #{inspect(err)}")
            raise "Cannot create storage directory: #{dir}"
        end
    end

    filename = "#{record_id}.bin"
    Path.join(dir, filename)
  end

  defp binary_content_type?(content_type) when is_binary(content_type) do
    content_type = String.downcase(content_type)

    Enum.any?(
      [
        "application/octet-stream",
        "image/",
        "video/",
        "audio/",
        "application/pdf",
        "application/zip",
        "application/gzip",
        "application/x-",
        "multipart/form-data"
      ],
      &String.contains?(content_type, &1)
    )
  end

  defp binary_content_type?(_), do: false

  defp text_content_type?(content_type) when is_binary(content_type) do
    content_type = String.downcase(content_type)

    Enum.any?(
      [
        "text/",
        "application/json",
        "application/xml",
        "application/javascript",
        "application/x-www-form-urlencoded"
      ],
      &String.contains?(content_type, &1)
    )
  end

  defp text_content_type?(_), do: false

  defp has_null_bytes?(content) when is_binary(content) do
    # Check first 8KB for null bytes (common in binary files)
    check_size = min(byte_size(content), 8192)
    check_content = binary_part(content, 0, check_size)
    String.contains?(check_content, <<0>>)
  end

  defp create_hex_dump(content, bytes_per_line \\ 16) when is_binary(content) do
    content
    |> :binary.bin_to_list()
    |> Enum.chunk_every(bytes_per_line)
    |> Enum.with_index()
    |> Enum.map(fn {line, index} ->
      offset = String.pad_leading(Integer.to_string(index * bytes_per_line, 16), 8, "0")

      hex_part =
        line
        |> Enum.map(&String.pad_leading(Integer.to_string(&1, 16), 2, "0"))
        |> Enum.join(" ")
        |> String.pad_trailing(bytes_per_line * 3 - 1)

      ascii_part =
        line
        |> Enum.map(fn byte -> if byte >= 32 and byte <= 126, do: <<byte>>, else: "." end)
        |> Enum.join()

      "#{offset}: #{hex_part} |#{ascii_part}|"
    end)
    |> Enum.join("\n")
  end

  defp is_compressed_content?(headers) when is_map(headers) do
    # Check for Content-Encoding header indicating compression
    encoding =
      Enum.find_value(
        ["content-encoding", "Content-Encoding", "CONTENT-ENCODING"],
        fn key ->
          case Map.get(headers, key) do
            value when is_binary(value) and value != "" -> String.downcase(value)
            _ -> nil
          end
        end
      )

    case encoding do
      nil -> false
      "identity" -> false
      # gzip, deflate, br, compress, etc.
      _ -> true
    end
  end

  defp is_compressed_content?(_), do: false
end
