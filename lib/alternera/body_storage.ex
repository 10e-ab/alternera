defmodule Alternera.BodyStorage do
  @moduledoc """
  Handles storage and retrieval of request/response bodies.

  For small bodies (< inline threshold), stores inline in the database.
  For large bodies (>= inline threshold), stores on disk and saves file path in database.

  Thresholds are configured via proxy_defaults config (see `Alternera.Settings.Defaults`).
  """

  require Logger

  alias Alternera.BinarySlice
  alias Alternera.ContentTypeDetector
  alias Alternera.HeaderUtils
  alias Alternera.HostPattern
  alias Alternera.LogSafe
  alias Alternera.Settings.Defaults
  alias Alternera.StorageUsage
  alias Alternera.TextCheck

  # Falls back to Defaults when HttpProxyServer hasn't started yet (e.g. in tests).
  # HttpProxyServer.init/1 caches this value into persistent_term for zero-cost hot-path reads.
  @doc """
  Returns the inline-vs-file storage threshold in bytes. Bodies below this
  size are stored inline in the database; bodies at or above are either
  stored to disk (allowlisted domains) or truncated to this size.
  """
  @spec inline_threshold() :: non_neg_integer()
  def inline_threshold do
    :persistent_term.get(
      {Alternera.Proxy.HttpProxyServer, :streaming_threshold},
      Defaults.body_inline_threshold_bytes()
    )
  end

  defp max_body_size(tenant_id),
    do: Alternera.Settings.get_storage_setting(tenant_id, :body_max_size_bytes)

  # Content type to file extension mapping
  @content_type_extensions %{
    "application/json" => ".json",
    "text/plain" => ".txt",
    "text/html" => ".html",
    "application/xml" => ".xml",
    "text/xml" => ".xml",
    "application/pdf" => ".pdf",
    "image/png" => ".png",
    "image/jpeg" => ".jpg",
    "image/jpg" => ".jpg",
    "image/gif" => ".gif",
    "image/svg+xml" => ".svg",
    "text/css" => ".css",
    "application/javascript" => ".js",
    "text/javascript" => ".js",
    "application/x-www-form-urlencoded" => ".txt",
    "application/octet-stream" => ".bin",
    "application/zip" => ".zip",
    "application/gzip" => ".gz",
    "text/csv" => ".csv",
    "application/vnd.ms-excel" => ".xls",
    "application/vnd.openxmlformats-officedocument.spreadsheetml.sheet" => ".xlsx"
  }

  # Get storage directory from configuration
  defp storage_dir do
    Application.get_env(:alternera, :storage_paths, [])[:body_storage_dir] ||
      "priv/body_storage"
  end

  @doc """
  Absolute path of the directory every body file must live under.
  """
  @spec storage_root() :: String.t()
  def storage_root, do: Path.expand(storage_dir())

  @doc """
  Whether `path` resolves to a location inside `storage_root/0`.

  Body file paths are persisted in columns that are writable over the API
  (`Testing.Test.response_body_file_path` and friends), so a path read back
  from the database is untrusted input: without this check a tenant could
  point a mock at any file the node can read and have the proxy stream it
  back. Callers that read or delete a stored body must gate on this.
  """
  @spec within_storage_root?(term()) :: boolean()
  def within_storage_root?(path) when is_binary(path) do
    root = storage_root()
    expanded = Path.expand(path)

    expanded == root or String.starts_with?(expanded, root <> "/")
  end

  def within_storage_root?(_), do: false

  @doc """
  Whether `path` resolves inside `tenant_id`'s own part of the storage root:
  `{root}/tenants/{tenant_id}/` (recorded bodies, `date_dir/3`) or
  `{root}/{tenant_id}/` (mock bodies and the partition tree,
  `Partition.Naming.storage_path/3`).

  `within_storage_root?/1` alone keeps a path off the rest of the host, but
  every tenant's files share that root: a tenant that learns another
  tenant's body file path could point a mock at it and have it copied into
  its own mock storage. Wherever the owning tenant is known, check this
  instead. A `tenant_id` that is not a UUID owns nothing.
  """
  @spec within_tenant_storage?(term(), term()) :: boolean()
  def within_tenant_storage?(path, tenant_id) when is_binary(path) and is_binary(tenant_id) do
    case Ecto.UUID.cast(tenant_id) do
      {:ok, uuid} ->
        root = storage_root()
        expanded = Path.expand(path)

        Enum.any?(
          [Path.join([root, "tenants", uuid]), Path.join(root, uuid)],
          &String.starts_with?(expanded, &1 <> "/")
        )

      :error ->
        false
    end
  end

  def within_tenant_storage?(_path, _tenant_id), do: false

  @type storage_type :: :inline_text | :inline_binary | :file
  @type storage_result :: %{
          storage_type: storage_type(),
          content: binary() | nil,
          file_path: String.t() | nil,
          content_type: String.t(),
          size: non_neg_integer(),
          is_truncated: boolean(),
          was_decompressed: boolean(),
          content_encoding: String.t() | nil
        }

  @doc """
  The content coding a head's `headers` name, lower case, or nil.

  Looked up once per body by the caller and handed to
  `decompress_response_body/3`, `content_encoded?/1` and `store_body/10`,
  which take it instead of the headers: each lookup walks the whole map,
  whose keys keep the head's spelling.
  """
  @spec content_encoding(term()) :: String.t() | nil
  def content_encoding(headers), do: get_content_encoding(headers)

  @doc """
  Decompresses a body by its content coding (`content_encoding/1`).
  Returns {decompressed_body, was_decompressed} tuple.

  This should be called by HttpExchangeRecorder to decompress responses
  before storing to database and broadcasting, while keeping the original
  compressed body for forwarding to clients.

  ## Options
  - `:enable_decompression` - Whether to decompress (default: true)
  """
  @spec decompress_response_body(binary(), String.t() | nil, keyword()) :: {binary(), boolean()}
  def decompress_response_body(body, encoding, opts \\ []) when is_binary(body) do
    if Keyword.get(opts, :enable_decompression, true) do
      maybe_decompress_body(body, encoding)
    else
      {body, false}
    end
  end

  @doc "Whether a content coding (`content_encoding/1`) is one other than `identity`."
  @spec content_encoded?(String.t() | nil) :: boolean()
  def content_encoded?(encoding) do
    Alternera.Compression.normalize_encoding(encoding) != "identity"
  end

  @doc """
  Stores body content with its content coding (`content_encoding/1`) and URL
  for better file naming.
  Tenant ID is required for proper folder organization.
  URL is required for meaningful file naming.
  Optionally accepts tenant settings to check for file storage domains.

  NOTE: This function now expects the body to ALREADY be decompressed if needed.
  Call decompress_response_body/3 first if you need to decompress.

  Storage logic:
  - Bodies larger than the tenant's `body_max_size_bytes` (0 is no limit):
    cut to that many bytes and marked truncated, then stored as below
  - Bodies below inline threshold: stored inline in DB
  - Bodies above inline threshold from domains in save_large_payload_to_file_domains: stored to file
  - Bodies above inline threshold from other domains: truncated to inline threshold and stored inline
  """
  @spec store_body(
          binary(),
          String.t(),
          String.t(),
          String.t() | nil,
          String.t() | nil,
          String.t(),
          map() | nil,
          boolean(),
          non_neg_integer() | nil,
          boolean()
        ) ::
          {:ok, storage_result()} | {:error, term()}
  def store_body(
        body,
        content_type,
        record_id,
        tenant_id,
        content_encoding,
        url,
        tenant \\ nil,
        was_decompressed \\ false,
        original_body_size \\ nil,
        already_truncated \\ false
      )
      when is_binary(body) and is_binary(url) do
    # Body is already decompressed by caller if needed
    # was_decompressed flag is passed in to track this. Past the tenant's
    # recording limit only its first `limit` bytes are kept, as the
    # streaming tee keeps them (`BodyTee`'s `:max_size`).
    {body_to_store, already_truncated} =
      cap_to_limit(body, max_body_size(tenant_id), already_truncated)

    # The inline-vs-file decision uses the DECODED body size (what we're
    # actually going to store), so that a 700-byte gzip wire body that
    # decodes to 70 KB still spills to file. `original_body_size` is the
    # wire (pre-decompression) size — kept for the reported `size` field
    # only. For streaming uploads where `body` is a placeholder (no bytes
    # buffered), the caller passes the real size via `original_body_size`
    # and `byte_size(body_to_store)` is 0; the decoded_size fallback
    # below preserves the legacy "placeholder + size" contract.
    decoded_size = byte_size(body_to_store)
    reported_size = original_body_size || decoded_size

    decision_size = if decoded_size > 0, do: decoded_size, else: reported_size

    threshold = inline_threshold()

    cond do
      decision_size <= threshold ->
        # Small payloads always stored inline.
        #
        # `already_truncated` is NOT always false here: the streaming
        # `Recording` path can hand us a body that was ALREADY cut to the
        # inline threshold by `BodyTee` (`:truncate` overflow) together with
        # the true wire size on `original_body_size`. Such a body is exactly
        # `threshold` bytes, so it lands in this "small payload" branch and
        # would otherwise be stored with `is_truncated: false` while `size`
        # claims the full length — a row that lies about completeness, and
        # the reason auto-created mocks replayed a 64 KB prefix as if it were
        # the whole response.
        store_inline(
          body_to_store,
          content_type,
          reported_size,
          content_encoding,
          already_truncated,
          was_decompressed
        )

      # Large payload - check if domain is allowed to store to file
      # and that the tenant and the disk have room for it
      should_store_to_file?(url, tenant) and
          StorageUsage.claim(tenant_id, byte_size(body_to_store)) == :ok ->
        store_to_file(
          body_to_store,
          content_type,
          record_id,
          tenant_id,
          reported_size,
          url,
          was_decompressed,
          content_encoding,
          already_truncated
        )

      true ->
        # Large payload from non-listed domain - truncate to inline threshold and store inline
        # Use min to handle cases where body is smaller than threshold (e.g., streaming placeholders)
        truncate_size = min(byte_size(body_to_store), threshold)
        truncated_body = binary_part(body_to_store, 0, truncate_size)
        # Pass original size and mark as truncated
        store_inline(
          truncated_body,
          content_type,
          reported_size,
          content_encoding,
          true,
          was_decompressed
        )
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
    if within_storage_root?(file_path) do
      read_stored_file(file_path)
    else
      Logger.error("Refusing to read body file outside storage root: #{file_path}")
      {:error, :path_outside_storage_root}
    end
  end

  def retrieve_body(_), do: {:error, :invalid_storage_info}

  defp read_stored_file(file_path) do
    case File.read(file_path) do
      {:ok, content} ->
        {:ok, content}

      {:error, :enoent} ->
        Logger.warning("Body file not found: #{file_path}")
        {:error, :file_not_found}

      {:error, reason} ->
        Logger.error("Failed to read body file #{file_path}: #{inspect(reason)}")
        {:error, reason}
    end
  end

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
    # Detached: the text branch below returns this binary verbatim, and its
    # callers put it in socket assigns (`DataMasker.retrieve_and_preview_file/3`
    # hands it back after a whole-file `File.read/1`). A shared slice would keep
    # the entire body file's contents in memory per expanded row, per operator.
    # The hex-dump branches build a fresh binary anyway, so this only ever
    # copies bytes that are about to be kept.
    preview_content = BinarySlice.truncate(content, max_bytes)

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
  Cleanup all recorded-traffic body files for a specific tenant.

  Covers both layouts: the date tree (`tenants/<id>/`) and the older period
  tree (`<id>/http/`, `<id>/websocket/`).

  A tenant's MOCK bodies also live under `<id>/`, one level above the period
  tree, and are deliberately left alone — they are configuration owned by
  `Testing.Test`, not recorded traffic. Deleting the whole `<id>` directory
  is reserved for tenant deletion.
  """
  @spec cleanup_tenant_files(String.t()) :: :ok | {:error, term()}
  def cleanup_tenant_files(tenant_id) when is_binary(tenant_id) do
    # The id becomes a path segment under `rm_rf`: anything but a UUID
    # (`..`, `/`, an empty string) would widen the delete.
    case Ecto.UUID.cast(tenant_id) do
      {:ok, uuid} ->
        remove_tenant_trees(uuid)

      :error ->
        Logger.error("Refused to clean up files for non-UUID tenant id #{inspect(tenant_id)}")
        {:error, :invalid_tenant_id}
    end
  end

  defp remove_tenant_trees(tenant_id) do
    # Every root is attempted: one that fails must not strand the others,
    # and reporting a flat failure while part of the tree is already gone
    # tells the operator less than nothing.
    error =
      [
        Path.join([storage_dir(), "tenants", tenant_id]),
        Path.join([storage_dir(), tenant_id, "http"]),
        Path.join([storage_dir(), tenant_id, "websocket"])
      ]
      |> Enum.reduce(nil, fn path, error ->
        case File.rm_rf(path) do
          {:ok, _removed} -> error
          {:error, reason, _file} -> error || reason
        end
      end)

    StorageUsage.measure(tenant_id)

    if error do
      Logger.error("Failed to cleanup files for tenant #{tenant_id}: #{inspect(error)}")
      {:error, error}
    else
      Logger.info("Cleaned up stored body files for tenant #{tenant_id}")
      :ok
    end
  end

  @doc """
  The bytes of every body file the tenant has: what `get_tenant_storage_stats/1`
  counts and its mocks' body files. A file with several names (a mock's body
  linked to the recording it came from) counts once. The files of bodies held
  while a pipeline's steps run and a response cache's copies do not count:
  they have limits of their own, and are gone soon.
  """
  @spec tenant_file_bytes(String.t()) :: non_neg_integer()
  def tenant_file_bytes(tenant_id) do
    case Ecto.UUID.cast(tenant_id) do
      {:ok, id} ->
        {bytes, _linked} =
          Enum.reduce(
            [Path.join([storage_dir(), "tenants", id]), Path.join(storage_dir(), id)],
            {0, MapSet.new()},
            &add_file_bytes/2
          )

        bytes

      :error ->
        0
    end
  end

  defp add_file_bytes(path, {bytes, linked} = acc) do
    case File.lstat(path) do
      {:ok, %File.Stat{type: :directory}} ->
        case File.ls(path) do
          {:ok, names} ->
            names
            |> Enum.reject(&(&1 == "cache" or held_file?(&1)))
            |> Enum.reduce(acc, &add_file_bytes(Path.join(path, &1), &2))

          {:error, reason} ->
            not_measured(path, reason)
            acc
        end

      {:ok, %File.Stat{type: :regular, links: links, size: size} = stat} when links > 1 ->
        file = {stat.major_device, stat.inode}

        if MapSet.member?(linked, file),
          do: acc,
          else: {bytes + size, MapSet.put(linked, file)}

      {:ok, %File.Stat{type: :regular, size: size}} ->
        {bytes + size, linked}

      {:ok, _other} ->
        acc

      {:error, reason} ->
        not_measured(path, reason)
        acc
    end
  end

  # Gone since it was listed, or the tenant has no such directory.
  defp not_measured(_path, :enoent), do: :ok

  defp not_measured(path, reason),
    do: Logger.warning("[BodyStorage] #{path} was not measured: #{inspect(reason)}")

  @doc "The ids of the tenants that have a directory in the body storage."
  @spec tenant_ids_with_files() :: [String.t()]
  def tenant_ids_with_files do
    [Path.join(storage_dir(), "tenants"), storage_dir()]
    |> Enum.flat_map(fn dir ->
      case File.ls(dir) do
        {:ok, names} ->
          names

        {:error, reason} ->
          not_measured(dir, reason)
          []
      end
    end)
    |> Enum.filter(&match?({:ok, _id}, Ecto.UUID.cast(&1)))
    |> Enum.uniq()
  end

  @doc """
  The free bytes of the disk that holds the body storage directory, or why
  they cannot be told.
  """
  @spec free_bytes() :: {:ok, non_neg_integer()} | {:error, term()}
  def free_bytes do
    root = storage_root()

    with :ok <- File.mkdir_p(root),
         # Kibibytes, for the file system holding the path.
         [{_id, _total_kib, available_kib, _capacity} | _] when is_integer(available_kib) <-
           :disksup.get_disk_info(String.to_charlist(root)) do
      {:ok, available_kib * 1024}
    else
      {:error, reason} -> {:error, {root, reason}}
      other -> {:error, {root, other}}
    end
  catch
    kind, reason -> {:error, {kind, reason}}
  end

  @doc """
  Removes a recorded body file whose bytes were counted when it was written
  (`StorageUsage.claim/2`), and takes them off the count of the tenant whose
  directory it is in.
  """
  @spec remove_counted(String.t()) :: :ok | {:error, File.posix()}
  def remove_counted(path) do
    size =
      case File.stat(path) do
        {:ok, %File.Stat{size: size}} -> size
        {:error, _reason} -> 0
      end

    with :ok <- File.rm(path), do: StorageUsage.release(tenant_of(path), size)
  end

  defp tenant_of(path) do
    with ["tenants", id | _rest] <-
           path |> Path.expand() |> Path.relative_to(storage_root()) |> Path.split(),
         {:ok, tenant_id} <- Ecto.UUID.cast(id) do
      tenant_id
    else
      _none -> nil
    end
  end

  @doc """
  Get storage statistics for a specific tenant.
  Returns the number of files and total size in bytes.
  """
  @spec get_tenant_storage_stats(String.t()) :: {:ok, map()} | {:error, term()}
  def get_tenant_storage_stats(tenant_id) when is_binary(tenant_id) do
    # Every root cleanup_tenant_files/1 removes: the date tree under
    # tenants/<id> plus the older per-period http/ and websocket/ trees.
    stats =
      tenant_id
      |> tenant_storage_roots()
      |> Enum.filter(&File.exists?/1)
      |> Enum.map(&collect_directory_stats/1)
      |> Enum.reduce(%{file_count: 0, total_size_bytes: 0}, fn stats, acc ->
        %{
          file_count: acc.file_count + stats.file_count,
          total_size_bytes: acc.total_size_bytes + stats.total_size_bytes
        }
      end)

    {:ok, Map.put(stats, :total_size_mb, Float.round(stats.total_size_bytes / 1_048_576, 2))}
  end

  defp tenant_storage_roots(tenant_id) do
    [
      Path.join([storage_dir(), "tenants", tenant_id]),
      Path.join([storage_dir(), tenant_id, "http"]),
      Path.join([storage_dir(), tenant_id, "websocket"])
    ]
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

  defp store_inline(
         body,
         content_type,
         original_size,
         content_encoding,
         was_truncated_from_large,
         was_decompressed
       ) do
    # Note: We no longer need to check headers for compression
    # because we've already decompressed the body before storing

    storage_type =
      cond do
        # CRITICAL: Check for null bytes FIRST to prevent PostgreSQL database errors
        # PostgreSQL text columns cannot store null bytes (0x00) even though they're valid UTF-8
        # This must come before content_type checks because the actual byte content
        # takes precedence over the Content-Type header
        # (e.g., null bytes with Content-Type: application/x-www-form-urlencoded)
        has_null_bytes?(body) ->
          :inline_binary

        # Check for invalid UTF-8 (would cause database errors)
        not TextCheck.utf8?(body) ->
          :inline_binary

        # Check if it's binary content by type or content inspection
        is_binary_content?(body, content_type) ->
          :inline_binary

        true ->
          :inline_text
      end

    # is_truncated says the recording kept only the start of the body: a
    # large payload from a host off `save_large_payload_to_file_domains`.
    # Nothing else sets it: a whole binary body is not cut because the
    # monitor's hex view shows only its start (that view limits itself),
    # and a test saved from the exchange reads the flag as a cut body.
    is_truncated = was_truncated_from_large

    # CRITICAL: Always use original_size - this represents the actual payload size
    # sent over the wire (from Content-Length header or actual bytes for chunked).
    # The body content may be truncated to the inline threshold for storage, but the size field
    # should always reflect the true payload size for accurate metrics.
    actual_size = original_size

    result = %{
      storage_type: storage_type,
      # Detached, never the caller's slice. This map is the long-lived end of
      # the recording path: it becomes the `http_exchanges` row that parks in
      # the `:exchange_buffer` ETS table until a flush, and its content feeds
      # the monitor's body previews. A body that arrived here as a
      # `binary_part/3` cut of a larger one — the truncate branch of
      # `store_body/10` above, or a prefix captured by `BodyTee` — would
      # otherwise keep every byte it was cut from alive for that whole window.
      content: BinarySlice.detach(body),
      file_path: nil,
      content_type: content_type,
      size: actual_size,
      is_truncated: is_truncated,
      was_decompressed: was_decompressed,
      content_encoding: content_encoding
    }

    {:ok, result}
  end

  # limit 0 is "no limit".
  defp cap_to_limit(body, limit, _truncated?) when limit > 0 and byte_size(body) > limit do
    Logger.info(
      "[BodyStorage] body of #{byte_size(body)} bytes over the #{limit}-byte recording " <>
        "limit; keeping its first #{limit} bytes"
    )

    {BinarySlice.truncate(body, limit), true}
  end

  defp cap_to_limit(body, _limit, truncated?), do: {body, truncated?}

  defp store_to_file(
         body,
         content_type,
         record_id,
         tenant_id,
         size,
         url,
         was_decompressed,
         content_encoding,
         truncated?
       ) do
    with :ok <- ensure_storage_dir(),
         file_path <- generate_file_path(record_id, tenant_id, url, content_type),
         :ok <- File.write(file_path, body) do
      # File storage preserves the full body, unless the recording limit
      # cut it; the UI may only show a preview
      result = %{
        storage_type: :file,
        content: nil,
        file_path: file_path,
        content_type: content_type,
        size: size,
        is_truncated: truncated?,
        was_decompressed: was_decompressed,
        content_encoding: content_encoding
      }

      {:ok, result}
    else
      {:error, reason} ->
        # `store_body/10` claimed them.
        StorageUsage.release(tenant_id, byte_size(body))
        {:error, reason}
    end
  end

  @doc """
  Directory holding the body files written on `date` for `tenant_id`.

  Path scheme: `{storage_dir}/tenants/{tenant_id}/[{subdir}/]{YYYY}/{MM}/{DD}`.

  Every writer of a stored body goes through here — `generate_file_path/4`
  for HTTP bodies (`store_body/9` and `BodyTee`) and `WebSocketRecorder`
  with `subdir: "ws"` — and so does `Partition.FileCleanup`, which deletes
  these directories when a traffic partition is dropped or truncated. Keep
  them on this one function: when the layouts drifted apart, retention
  deleted a directory nothing wrote to and every spilled body leaked.
  """
  @spec date_dir(String.t() | nil, Date.t(), String.t() | nil) :: String.t()
  def date_dir(tenant_id, %Date{} = date, subdir \\ nil) do
    year = to_string(date.year)
    month = date.month |> to_string() |> String.pad_leading(2, "0")
    day = date.day |> to_string() |> String.pad_leading(2, "0")

    segments =
      [storage_dir(), "tenants", tenant_dir_segment(tenant_id), subdir, year, month, day]
      |> Enum.reject(&is_nil/1)

    Path.join(segments)
  end

  # SECURITY: a tenant id reaches this path from recorded traffic, so anything
  # that isn't a UUID is parked under "system" rather than trusted as a path
  # segment.
  defp tenant_dir_segment(nil), do: "system"

  defp tenant_dir_segment(<<_::128>> = uuid), do: Ecto.UUID.cast!(uuid)

  defp tenant_dir_segment(id) when is_binary(id) do
    case Ecto.UUID.cast(id) do
      {:ok, valid_uuid} -> valid_uuid
      :error -> "system"
    end
  end

  defp tenant_dir_segment(_), do: "system"

  # mkdir_p one level at a time — a single mkdir_p can fail on some
  # filesystems where the stepwise walk succeeds.
  defp mkdir_ancestors(dir) do
    dir
    |> Path.split()
    |> Enum.reduce_while({:ok, nil}, fn segment, {:ok, acc} ->
      path = if acc, do: Path.join(acc, segment), else: segment

      case File.mkdir_p(path) do
        :ok -> {:cont, {:ok, path}}
        {:error, reason} -> {:halt, {:error, reason}}
      end
    end)
    |> case do
      {:ok, _} -> :ok
      {:error, reason} -> {:error, reason}
    end
  end

  @doc """
  Generates the canonical on-disk path for a body file based on tenant,
  record id, url, and content type. Creates parent directories as needed.

  Public so callers that stream bodies to disk (e.g. `BodyTee`) write to
  the same path scheme that `store_body/9` would use.
  """
  @spec generate_file_path(String.t(), String.t() | nil, String.t(), String.t()) :: String.t()
  def generate_file_path(record_id, tenant_id, url, content_type) do
    dir = date_dir(tenant_id, Date.utc_today())

    # Create directory with better error handling
    case File.mkdir_p(dir) do
      :ok ->
        :ok

      {:error, reason} ->
        Logger.error("Failed to create directory #{dir}: #{inspect(reason)}")

        # Try to create parent directories one by one. The walk starts at the
        # root, so it covers the storage directory itself.
        case mkdir_ancestors(dir) do
          :ok ->
            :ok

          {:error, err} ->
            Logger.error("Failed to create storage directory structure: #{inspect(err)}")
            raise "Cannot create storage directory: #{dir}"
        end
    end

    # Generate filename with endpoint and proper extension
    endpoint = extract_endpoint_from_url(url)
    extension = content_type_to_extension(content_type)

    # Format: <record_id>_<endpoint>.<extension>
    # The record_id ensures uniqueness, endpoint provides context. It names
    # one file: an exchange's body is stored under `<exchange>-request` or
    # `<exchange>-response`, since both may have the same extension.
    filename = "#{record_id}_#{endpoint}#{extension}"
    Path.join(dir, filename)
  end

  # `<exchange>-held-<side>` and the suffixes the codecs add to a side
  # (`-raw`, `-decoded`, `-entity`), or a step wrote a body to
  # (`-edited-N`, `Plugin.Host.open_body_spool/2`) or the runner wrote the
  # body a step left in memory out to (`-edited-N`, `Pipelines.Runner`'s
  # `settle_body/4`), or the codec compressed a changed body into again
  # (`-encoded-N`, `Streaming.BodyRewrite`'s `encode/3`), `N` unique per
  # file, or a streamed rewrite's
  # `streamed-request` / `streamed-response` side (the H1 and H2 codecs'
  # body-as-sent copy of a Transform filter), then `generate_file_path/4`'s `_`
  # before the URL's endpoint. The record id has no `_`, so a recorded
  # body whose endpoint happens to contain `-held-` never matches. That
  # rests on every `:exchange_id` passed to `BodySpool.open/1` being a UUID (the
  # codecs' record ids and `ForwardCall`'s `Uniq.UUID.uuid7/0`): an id
  # with a `_` would make its spool files unsweepable.
  @held_file ~r/\A[^_]*-held-(?:(?:request|response|call)(?:-raw|-decoded|-entity|-edited-\d+|-encoded-\d+)?|streamed-(?:request|response))_/

  @edited_file ~r/\A[^_]*-held-[a-z]+-edited-\d+_/

  @doc """
  Whether `path` names a file a step wrote the body it leaves to
  (`Plugin.Host.open_body_spool/2`) or the runner wrote it out to
  (`Pipelines.Runner`'s `settle_body/4`), side `<side>-edited-N`.
  """
  @spec edited_file?(Path.t()) :: boolean()
  def edited_file?(path), do: Regex.match?(@edited_file, Path.basename(path))

  @doc """
  Whether `path` names a `Proxy.BodySpool` file (or a `Plugin.Body.link/1` of
  one): what `TempFileCleanup` may sweep.
  """
  @spec held_file?(Path.t()) :: boolean()
  def held_file?(path), do: Regex.match?(@held_file, Path.basename(path))

  defp binary_content_type?(content_type) when is_binary(content_type) do
    content_type = HeaderUtils.lower_value(content_type)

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

  # One rule for which media types are text, shared with the recorder's
  # detector: `ContentTypeDetector.text_type?/1`.
  defp text_content_type?(content_type), do: ContentTypeDetector.text_type?(content_type)

  defp has_null_bytes?(content) when is_binary(content) do
    # Check first 8KB for null bytes (common in binary files)
    check_size = min(byte_size(content), 8192)
    check_content = binary_part(content, 0, check_size)
    :binary.match(check_content, HeaderUtils.pattern(:nul, <<0>>)) != :nomatch
  end

  defp create_hex_dump(content, bytes_per_line \\ 16) when is_binary(content) do
    content
    |> :binary.bin_to_list()
    |> Enum.chunk_every(bytes_per_line)
    |> Enum.with_index()
    |> Enum.map_join("\n", fn {line, index} ->
      offset = String.pad_leading(Integer.to_string(index * bytes_per_line, 16), 8, "0")

      hex_part =
        line
        |> Enum.map_join(" ", &String.pad_leading(Integer.to_string(&1, 16), 2, "0"))
        |> String.pad_trailing(bytes_per_line * 3 - 1)

      ascii_part =
        Enum.map_join(line, fn byte -> if byte >= 32 and byte <= 126, do: <<byte>>, else: "." end)

      "#{offset}: #{hex_part} |#{ascii_part}|"
    end)
  end

  @doc """
  Maps content type to file extension.
  """
  def content_type_to_extension(content_type) when is_binary(content_type) do
    main_type =
      content_type
      |> String.split(";")
      |> List.first()
      |> HeaderUtils.trim()
      |> HeaderUtils.lower_value()

    Map.get(@content_type_extensions, main_type, ".dat")
  end

  def content_type_to_extension(_), do: ".dat"

  @doc """
  Extracts a safe filename from a URL endpoint.
  """
  def extract_endpoint_from_url(url) when is_binary(url) do
    # Parse the URL
    uri = URI.parse(url)

    # Get the path, default to root if empty
    path = uri.path || "/"

    # Split path and get the last segment
    segments = String.split(path, "/", trim: true)

    last_segment =
      case segments do
        [] -> "root"
        list -> List.last(list)
      end

    # Remove any file extension from the segment
    base_name =
      last_segment
      |> String.split(".")
      |> List.first()

    # Sanitize for filesystem (remove special characters, limit length)
    sanitized =
      base_name
      |> String.replace(~r/[^a-zA-Z0-9_-]/, "_")
      # Limit length to prevent overly long filenames
      |> String.slice(0, 50)

    # Return sanitized name or "unknown" if empty
    if sanitized == "" do
      "unknown"
    else
      sanitized
    end
  rescue
    _ -> "unknown"
  end

  @doc """
  What a recording does with a body that crosses the inline threshold, given
  the request URL and tenant id: `recording_strategy_for/3`, and `:truncate`
  in place of `:spill_to_file` when the tenant's limit on body files is
  reached or the disk is low (`StorageUsage.room/2`). Decided before the body
  starts, so that a compressed one that will be cut is decompressed as it is
  captured (`Streaming.Recording`); one that outgrows the room while it is
  written stops there (`Proxy.BodyTee`).

  Every codec decides it here. tenant_id may be nil: `:truncate`.
  """
  @spec overflow_strategy_for(String.t(), String.t() | nil, map() | nil) ::
          :spill_to_file | :truncate
  def overflow_strategy_for(url, tenant_id, metadata \\ nil) do
    with :spill_to_file <- recording_strategy_for(url, tenant_id, metadata),
         # What a spill claims first: a full tenant has less than that left.
         {:error, _full} <- StorageUsage.room(tenant_id, inline_threshold() + 1) do
      :truncate
    else
      :ok -> :spill_to_file
      :truncate -> :truncate
    end
  end

  @doc """
  What the settings say of a large body: a Configuration step's
  `large_body_recording` (the `directives` of the exchange's
  `ExchangeMetadata`, merged from the matched pipelines) when one set it,
  else `:spill_to_file` if the URL's host matches a pattern in the tenant's
  `save_large_payload_to_file_domains`, otherwise `:truncate`.
  """
  @spec recording_strategy_for(String.t(), String.t() | nil, map() | nil) ::
          :spill_to_file | :truncate
  def recording_strategy_for(_url, nil, _metadata), do: :truncate

  def recording_strategy_for(_url, _tenant_id, %{directives: %{large_body_recording: strategy}})
      when strategy in [:spill_to_file, :truncate],
      do: strategy

  def recording_strategy_for(url, tenant_id, _metadata)
      when is_binary(url) and is_binary(tenant_id) do
    patterns = Alternera.Settings.get_save_large_payload_to_file_domains(tenant_id)
    if matches_any_pattern?(url, patterns), do: :spill_to_file, else: :truncate
  end

  def recording_strategy_for(_url, _tenant_id, _metadata), do: :truncate

  defp matches_any_pattern?(_url, []), do: false
  defp matches_any_pattern?(_url, nil), do: false

  defp matches_any_pattern?(url, patterns) when is_list(patterns) do
    HostPattern.host_in_list?(URI.parse(url).host || "", patterns)
  end

  @doc """
  Checks if a URL matches any of the tenant's file storage domain patterns.
  Returns true if the URL should be stored to file based on domain patterns.
  """
  @spec should_store_to_file?(String.t(), map() | nil) :: boolean()
  def should_store_to_file?(_url, nil), do: false

  def should_store_to_file?(url, tenant) when is_binary(url) and is_map(tenant) do
    domains = Map.get(tenant, :save_large_payload_to_file_domains, [])

    result =
      case domains do
        nil ->
          false

        [] ->
          false

        patterns when is_list(patterns) ->
          uri = URI.parse(url)
          host = uri.host || ""

          HostPattern.host_in_list?(host, patterns)
      end

    # Debug logging to trace file storage decision
    Logger.debug(
      "[BodyStorage] should_store_to_file? url=#{LogSafe.url(url)}, domains=#{inspect(domains)}, result=#{result}"
    )

    result
  end

  def should_store_to_file?(_url, _tenant), do: false

  # Decompresses body content by its content coding (`content_encoding/1`).
  # Returns {decompressed_body, was_decompressed} tuple.
  #
  # This is used to decompress responses before storing them in the database,
  # allowing full-text search while the original compressed body is recompressed
  # before being sent to clients.
  defp maybe_decompress_body(body, encoding) when is_binary(body) do
    case encoding do
      nil ->
        {body, false}

      "identity" ->
        {body, false}

      encoding when encoding in ["gzip", "x-gzip", "deflate", "br", "zstd"] ->
        # Capped: a compressed body under the inline threshold can be a
        # decompression bomb inflating to gigabytes — the storage path must
        # never materialize unbounded output (docs/design/WS_RECORDER_DROP_RETHINK.md
        # audit). Over the ceiling we store the compressed bytes as-is, same
        # as any other decompression failure.
        cap = Defaults.max_decompressed_body_bytes()

        case Alternera.Compression.decompress_capped(body, encoding, cap) do
          {:ok, decompressed} ->
            {decompressed, true}

          {:error, :decompressed_too_large} ->
            Logger.warning(
              "Body (#{encoding}) decompresses past the #{cap}-byte storage ceiling — " <>
                "storing compressed as-is"
            )

            {body, false}

          {:error, reason} ->
            Logger.warning("Failed to decompress body (#{encoding}): #{inspect(reason)}")
            {body, false}
        end

      other ->
        Logger.debug("Unknown content-encoding '#{other}' - storing as-is")
        {body, false}
    end
  end

  defp get_content_encoding(headers) when is_map(headers) do
    # Header keys are stored original-case (project convention), so match the
    # field name case-INSENSITIVELY rather than guessing a fixed set of casings —
    # an upstream sending e.g. `Content-encoding: gzip` would otherwise skip
    # storage-side decompression entirely.
    Enum.find_value(headers, fn {key, value} ->
      if is_binary(key) and HeaderUtils.lower?(key, "content-encoding") and
           is_binary(value) and value != "" do
        HeaderUtils.lower_value(value)
      end
    end)
  end

  defp get_content_encoding(_), do: nil
end
