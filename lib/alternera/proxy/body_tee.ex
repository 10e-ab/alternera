defmodule Alternera.Proxy.BodyTee do
  @moduledoc """
  Sink-only body capture for the byte-faithful forwarding paths.

  The byte-faithful paths (`ByteFaithfulForward` for HTTP/1.1 and
  `Streaming.H2Codec` for HTTP/2) forward bytes to the peer via direct
  socket writes; the bytes captured here are used **only** for recording.

  Three storage modes, picked at `init/1` time:

    * `:memory` — buffer in iodata; default for bodies expected to be small.
      Once the buffer reaches `:threshold`, transitions automatically to one
      of the next two modes based on `:on_overflow`.
    * `:file` — once `:threshold` bytes have been captured, the in-memory
      buffer is flushed to a file at `BodyStorage`'s canonical path and
      subsequent bytes go straight to the file. Used when the request's
      domain is in the tenant's `save_large_payload_to_file_domains`
      allowlist.
    * `:truncate` — once `:threshold` bytes have been captured, further
      bytes are dropped from the recording (forwarding to the peer is
      independent and continues unimpeded). The recording is marked as
      truncated, with `total_size` reflecting the true byte count.

  A fourth mode, `:discard`, captures no bytes at all (for tenants with
  recording disabled or per-stream opt-out).

  `:max_size` caps what is kept: the tenant's recording limit
  (`body_max_size_bytes`). A file stops growing at that many bytes (the
  file is closed, later bytes are only counted, mode `:capped`), and
  `finalize/1` returns `{:file_truncated, path, total_size}`; a cap below
  the threshold lowers the threshold and truncates in memory instead of
  spilling. nil or 0 is no cap.

  This module **does not** read from sockets, decompress, or redact. Those
  concerns live with the recorder and `BodyStorage`. BodyTee is a pure
  byte sink with deterministic, threshold-driven mode transitions.

  ## Usage

      tee =
        BodyTee.init(
          tenant_id: tenant_id,
          record_id: record_id,
          url: url,
          content_type: content_type,
          on_overflow: :spill_to_file,           # or :truncate or :discard
          threshold: BodyStorage.inline_threshold()
        )

      tee = BodyTee.capture(tee, chunk1)
      tee = BodyTee.capture(tee, chunk2)
      ...

      case BodyTee.finalize(tee) do
        {:inline, body, size, false} -> ...      # in-memory, complete
        {:inline, body, size, true}  -> ...      # in-memory, truncated
        {:file, path, size}          -> ...      # spilled to disk
        {:file_truncated, path, size} -> ...     # spilled, cut at :max_size
        {:discarded, size}           -> ...      # nothing captured
        {:capture_failed, size}      -> ...      # file write failed mid-stream
      end

  On crash paths where `finalize/1` is not reached, call `discard/1` to
  close any open file descriptor and remove the partial file.
  """

  require Logger

  alias Alternera.BodyStorage
  alias Alternera.HeaderUtils
  alias Alternera.StorageUsage
  alias Alternera.TextCheck

  @type on_overflow :: :spill_to_file | :truncate | :discard

  @type result ::
          {:inline, binary(), non_neg_integer(), boolean()}
          | {:file, String.t(), non_neg_integer()}
          | {:file_truncated, String.t(), non_neg_integer()}
          | {:discarded, non_neg_integer()}
          | {:capture_failed, non_neg_integer()}

  defstruct [
    :mode,
    :on_overflow,
    :threshold,
    :tenant_id,
    :record_id,
    :url,
    :content_type,
    :file_path,
    :fd,
    :file_mode,
    :max_size,
    :path,
    counted?: true,
    acc: [],
    acc_size: 0,
    total_size: 0,
    truncated?: false,
    capture_failed?: false
  ]

  @type t :: %__MODULE__{
          mode: :memory | :file | :capped | :discard,
          on_overflow: on_overflow(),
          threshold: non_neg_integer(),
          tenant_id: String.t() | nil,
          record_id: String.t() | nil,
          url: String.t() | nil,
          content_type: String.t() | nil,
          file_path: String.t() | nil,
          file_mode: non_neg_integer() | nil,
          max_size: pos_integer() | nil,
          path: String.t() | nil,
          counted?: boolean(),
          fd: :file.io_device() | nil,
          acc: iodata(),
          acc_size: non_neg_integer(),
          total_size: non_neg_integer(),
          truncated?: boolean(),
          capture_failed?: boolean()
        }

  @doc """
  Initialize a fresh capture.

  Required option: `:on_overflow`. The remaining options are required only
  for the `:spill_to_file` overflow path:

    * `:tenant_id`     — used for the on-disk path scheme
    * `:record_id`     — used for the on-disk filename
    * `:url`           — used for the on-disk filename + extension
    * `:content_type`  — used for the on-disk extension
    * `:threshold`     — defaults to `BodyStorage.inline_threshold()`
    * `:file_mode`     — permission bits set on the file right after it is
      created (with the umask's mode) and before the first byte is written
      (`Proxy.BodySpool`: `0o600`); the umask's when absent
    * `:max_size`      — the most bytes kept (see the moduledoc); nil or 0
      for no cap. Recording only: a pipeline's spool must hold the whole
      body it forwards
    * `:path`          — the file to spill to, in place of `BodyStorage`'s
      path for the recording (`Pipelines.Store.ResponseFill`: a response
      cache's spill file); its directory must exist
    * `:counted`       — whether the file's bytes count against the tenant's
      limit on body files (`StorageUsage`), as a recording's do: the
      default. Refused at the spill, the start in memory is kept as
      `:truncate` keeps it; refused later, the file stops where it is, as
      at `:max_size`. `false` for a file with a budget of its own
      (`Proxy.BodySpool`, `Pipelines.Store.ResponseFill`)

  When `on_overflow: :discard`, captures nothing — `capture/2` is a no-op
  except for size accounting and `finalize/1` returns `{:discarded, size}`.
  """
  @spec init(keyword()) :: t()
  def init(opts) do
    on_overflow = Keyword.fetch!(opts, :on_overflow)

    case on_overflow do
      :discard ->
        %__MODULE__{
          mode: :discard,
          on_overflow: :discard,
          threshold: 0
        }

      mode when mode in [:spill_to_file, :truncate] ->
        threshold = Keyword.get(opts, :threshold, BodyStorage.inline_threshold())
        max_size = max_size(Keyword.get(opts, :max_size))

        # A cap at or below the threshold never needs a file: whatever is
        # kept fits in memory.
        {threshold, mode} =
          if max_size && max_size <= threshold,
            do: {max_size, :truncate},
            else: {threshold, mode}

        %__MODULE__{
          mode: :memory,
          on_overflow: mode,
          threshold: threshold,
          max_size: max_size,
          tenant_id: Keyword.get(opts, :tenant_id),
          record_id: Keyword.get(opts, :record_id),
          url: Keyword.get(opts, :url),
          content_type: Keyword.get(opts, :content_type),
          file_mode: Keyword.get(opts, :file_mode),
          path: Keyword.get(opts, :path),
          counted?: Keyword.get(opts, :counted, true)
        }
    end
  end

  defp max_size(size) when is_integer(size) and size > 0, do: size
  defp max_size(_none), do: nil

  @doc """
  Append bytes to the capture. Always updates `total_size`. Below the
  threshold the bytes are appended to the in-memory accumulator. At the
  threshold boundary the tee transitions to its overflow mode (`:file`
  for `:spill_to_file`, marks `truncated?` for `:truncate`, no-op for
  `:discard`).
  """
  @spec capture(t(), binary() | iodata()) :: t()
  def capture(tee, bytes) when is_binary(bytes), do: capture_binary(tee, bytes)

  # Past the threshold only the size counts, so iodata is not flattened for it.
  def capture(%__MODULE__{mode: :memory, truncated?: true} = tee, iodata),
    do: %{tee | total_size: tee.total_size + IO.iodata_length(iodata)}

  def capture(%__MODULE__{mode: mode} = tee, iodata) when mode in [:discard, :capped],
    do: %{tee | total_size: tee.total_size + IO.iodata_length(iodata)}

  def capture(tee, iodata) do
    capture_binary(tee, IO.iodata_to_binary(iodata))
  end

  defp capture_binary(tee, <<>>), do: tee

  defp capture_binary(%__MODULE__{mode: mode, total_size: total} = tee, bytes)
       when mode in [:discard, :capped] do
    %{tee | total_size: total + byte_size(bytes)}
  end

  # The bytes that reach the cap: the part that fits is written, the file
  # closed, and the rest only counted.
  defp capture_binary(%__MODULE__{mode: :file, max_size: max, total_size: total} = tee, bytes)
       when is_integer(max) and total + byte_size(bytes) > max do
    room = max - total
    tee = write_file(tee, binary_part(bytes, 0, room))

    case tee do
      %__MODULE__{mode: :file, fd: fd} ->
        _ = File.close(fd)

        Logger.info(
          "[BodyTee] #{tee.file_path} reached the #{max}-byte recording limit; " <>
            "the rest of the body is counted, not kept"
        )

        %{tee | mode: :capped, fd: nil, total_size: total + byte_size(bytes)}

      failed ->
        %{failed | total_size: total + byte_size(bytes)}
    end
  end

  defp capture_binary(%__MODULE__{mode: :file} = tee, bytes), do: write_file(tee, bytes)

  defp capture_binary(%__MODULE__{mode: :memory} = tee, bytes) do
    bytes_size = byte_size(bytes)
    new_total = tee.total_size + bytes_size

    cond do
      tee.truncated? ->
        # We've already overflowed in :truncate mode. Just account size.
        %{tee | total_size: new_total}

      tee.acc_size + bytes_size <= tee.threshold ->
        # Fits entirely in memory.
        %{
          tee
          | acc: [tee.acc, retain(bytes)],
            acc_size: tee.acc_size + bytes_size,
            total_size: new_total
        }

      true ->
        # Crossing the threshold mid-chunk. Split the chunk: the prefix
        # (first `room` bytes) fills the in-memory accumulator exactly,
        # the suffix triggers the overflow handler.
        room = tee.threshold - tee.acc_size

        {prefix, suffix} =
          if room > 0,
            do: {binary_part(bytes, 0, room), binary_part(bytes, room, bytes_size - room)},
            else: {<<>>, bytes}

        tee = %{
          tee
          | acc: if(room > 0, do: [tee.acc, retain(prefix)], else: tee.acc),
            acc_size: tee.acc_size + room,
            total_size: new_total
        }

        handle_overflow(tee, suffix)
    end
  end

  defp write_file(tee, <<>>), do: tee

  defp write_file(%__MODULE__{mode: :file} = tee, bytes) do
    case claim(tee, byte_size(bytes)) do
      :ok ->
        append(tee, bytes)

      {:error, _full} ->
        tee = stop_here(tee)
        %{tee | total_size: tee.total_size + byte_size(bytes)}
    end
  end

  defp claim(%__MODULE__{counted?: false}, _bytes), do: :ok
  defp claim(%__MODULE__{tenant_id: tenant_id}, bytes), do: StorageUsage.claim(tenant_id, bytes)

  # What a removed file had claimed goes back.
  defp release(%__MODULE__{counted?: false}, _bytes), do: :ok

  defp release(%__MODULE__{tenant_id: tenant_id}, bytes),
    do: StorageUsage.release(tenant_id, bytes)

  defp append(%__MODULE__{fd: fd, total_size: total} = tee, bytes) do
    # :file.write/2 (not IO.binwrite/2): the fd is a :raw device, and
    # IO.binwrite raises ErlangError on write failure instead of
    # returning an error tuple — which would crash the capture instead
    # of degrading it.
    case :file.write(fd, bytes) do
      :ok ->
        %{tee | total_size: total + byte_size(bytes)}

      {:error, reason} ->
        Logger.error(
          "[BodyTee] file write failed for #{tee.file_path}: #{inspect(reason)} — " <>
            "body capture failed; removing partial file"
        )

        # Close the broken FD and remove the partial file. The in-memory
        # accumulator was cleared when file mode opened, so there is no
        # retrievable prefix left — keeping the partial file would only
        # orphan it on disk, and reporting it as a truncated-inline body
        # would fabricate a plausible-looking empty capture. Mark the tee
        # as capture-failed: subsequent bytes are only counted
        # (`truncated?` short-circuits the memory path), and `finalize/1`
        # reports `{:capture_failed, total_size}` so recorders store an
        # honest "no content captured" result. total_size still reflects
        # true size.
        _ = File.close(fd)
        _ = File.rm(tee.file_path)
        release(tee, total + byte_size(bytes))

        %{
          tee
          | mode: :memory,
            fd: nil,
            file_path: nil,
            truncated?: true,
            capture_failed?: true,
            total_size: total + byte_size(bytes)
        }
    end
  end

  # The accumulator outlives the chunk it was handed, so it keeps a copy of a
  # slice rather than the slice: a 64 KiB prefix of a 16 MiB inflate output,
  # or a chunk cut out of a large socket read, otherwise holds all of it in
  # memory until the body is finalized.
  defp retain(bytes) do
    if :binary.referenced_byte_size(bytes) > byte_size(bytes),
      do: :binary.copy(bytes),
      else: bytes
  end

  defp handle_overflow(%__MODULE__{on_overflow: :truncate} = tee, _suffix) do
    %{tee | truncated?: true}
  end

  defp handle_overflow(%__MODULE__{on_overflow: :spill_to_file} = tee, suffix) do
    case claim(tee, tee.acc_size) do
      :ok -> spill(tee, suffix)
      {:error, _full} -> %{tee | truncated?: true}
    end
  end

  defp spill(tee, suffix) do
    case open_overflow_file(tee) do
      {:ok, fd, path} ->
        # Flush the in-memory accumulator (which is now exactly `threshold`
        # bytes) to the file, then write the suffix that triggered overflow.
        # :file.write/2 rather than IO.binwrite/2 — see capture_binary/2.
        case :file.write(fd, tee.acc) do
          :ok ->
            # The suffix goes through the file path so that a cap it crosses
            # is applied; `total_size` already counts it.
            %{tee | mode: :file, fd: fd, file_path: path, acc: [], acc_size: 0}
            |> Map.update!(:total_size, &(&1 - byte_size(suffix)))
            |> capture_binary(suffix)

          {:error, reason} ->
            Logger.error(
              "[BodyTee] failed to write to overflow file #{path}: #{inspect(reason)} — degrading to truncate"
            )

            _ = File.close(fd)
            _ = File.rm(path)
            release(tee, tee.acc_size)
            %{tee | truncated?: true}
        end

      {:error, reason} ->
        Logger.error(
          "[BodyTee] failed to open overflow file: #{inspect(reason)} — degrading to truncate"
        )

        release(tee, tee.acc_size)

        %{tee | truncated?: true}
    end
  end

  defp open_overflow_file(tee) do
    path =
      tee.path ||
        BodyStorage.generate_file_path(
          tee.record_id || "no_record",
          tee.tenant_id,
          tee.url || "",
          tee.content_type || "application/octet-stream"
        )

    with {:ok, fd} <- File.open(path, [:write, :binary, :raw]),
         :ok <- restrict_mode(fd, path, tee.file_mode) do
      {:ok, fd, path}
    end
  rescue
    e ->
      Logger.error(
        "[BodyTee] generate_file_path/open raised: #{Exception.format(:error, e, __STACKTRACE__)}"
      )

      {:error, :path_generation_failed}
  end

  defp restrict_mode(_fd, _path, nil), do: :ok

  defp restrict_mode(fd, path, mode) do
    case File.chmod(path, mode) do
      :ok ->
        :ok

      {:error, reason} ->
        _ = File.close(fd)
        _ = File.rm(path)
        {:error, {:chmod, reason}}
    end
  end

  @doc """
  Lowers the threshold of a tee still in memory to `bytes`, no lower than
  what it holds: the next capture past it spills (`:spill_to_file`) or
  truncates. A holder whose memory ran out moves the body to its file
  early (`Proxy.BodySpool`). A tee in any other state is returned as it is.
  """
  @spec spill_at(t(), non_neg_integer()) :: t()
  def spill_at(%__MODULE__{mode: :memory, truncated?: false} = tee, bytes)
      when is_integer(bytes) and bytes >= 0,
      do: %{tee | threshold: min(tee.threshold, max(bytes, tee.acc_size))}

  def spill_at(%__MODULE__{} = tee, _bytes), do: tee

  @doc """
  Account for bytes that crossed the wire but were never fed through
  `capture/2` — for bridge paths that forward bytes directly to the peer
  socket and only hand the recorder a bounded prefix (e.g. the H1→H2
  translator's `response_body_recorded` capped at `body_inspect_max_bytes`).

  Bumps `total_size` by `size`. When the tee holds inline content
  (`:memory` mode), the captured bytes are now a strict prefix of the real
  body, so the capture is also marked truncated — `finalize/1` then
  returns `{:inline, body, total, true}` and `to_recording_result/2`
  emits the `is_truncated` storage marker, exactly as if the extra bytes
  had overflowed a `:truncate` capture. `:discard` and `:file` modes only
  count the bytes (their results carry no inline-truncation marker).
  """
  @spec add_uncaptured_size(t(), non_neg_integer()) :: t()
  def add_uncaptured_size(%__MODULE__{} = tee, 0), do: tee

  def add_uncaptured_size(%__MODULE__{} = tee, size) when is_integer(size) and size > 0 do
    tee = %{tee | total_size: tee.total_size + size}

    case tee.mode do
      :memory -> %{tee | truncated?: true}
      _ -> tee
    end
  end

  @doc """
  Finalize the capture. Closes the file descriptor if one was opened.
  Returns one of:

    * `{:inline, body, total_size, truncated?}`
    * `{:file, path, total_size}`
    * `{:file_truncated, path, total_size}` — the file holds the first
      `:max_size` bytes
    * `{:discarded, total_size}`
    * `{:capture_failed, total_size}` — a mid-stream file write failed;
      no captured bytes are retrievable, but `total_size` is the true
      byte count that crossed the wire
  """
  @spec finalize(t()) :: result()
  def finalize(%__MODULE__{capture_failed?: true, total_size: total}) do
    {:capture_failed, total}
  end

  def finalize(%__MODULE__{mode: :discard, total_size: total}) do
    {:discarded, total}
  end

  def finalize(%__MODULE__{mode: :file, fd: fd, file_path: path, total_size: total}) do
    _ = File.close(fd)
    {:file, path, total}
  end

  def finalize(%__MODULE__{mode: :capped, file_path: path, total_size: total}) do
    {:file_truncated, path, total}
  end

  def finalize(%__MODULE__{mode: :memory} = tee) do
    {:inline, IO.iodata_to_binary(tee.acc), tee.total_size, tee.truncated?}
  end

  @doc """
  Stops a spilled tee's file where it is, as if it had reached `:max_size`
  there: the file is closed, later bytes are only counted, and `finalize/1`
  gives the file cut at what it holds (`{:file_truncated, path, total}`).
  For a tee whose file may not grow (a disk budget that is full). A tee
  not writing a file is returned as it is.
  """
  @spec stop_here(t()) :: t()
  def stop_here(%__MODULE__{mode: :file, fd: fd, total_size: total} = tee) do
    _ = File.close(fd)
    %{tee | mode: :capped, fd: nil, max_size: total}
  end

  def stop_here(%__MODULE__{} = tee), do: tee

  @doc """
  Release any open file descriptor and remove the partial file. Use on
  crash / abort paths where `finalize/1` is not reached.
  """
  @spec discard(t()) :: :ok
  def discard(%__MODULE__{mode: :file, fd: fd} = tee) do
    _ = File.close(fd)
    remove(tee)
  end

  def discard(%__MODULE__{mode: :capped} = tee), do: remove(tee)

  def discard(%__MODULE__{}), do: :ok

  # A capped file holds its first `max_size` bytes.
  defp remove(%__MODULE__{file_path: path} = tee) do
    if File.rm(path) == :ok,
      do: release(tee, if(tee.mode == :capped, do: tee.max_size, else: tee.total_size))

    :ok
  end

  @doc """
  Finalize a tee and shape the result for the recording pipeline.

  Returns `{body, size, body_storage, content_type}`:

    * `body` — inline bytes (empty for file/discarded modes)
    * `size` — true byte count that crossed the wire
    * `body_storage` — `nil` for the common inline-not-truncated case
      (so the recorder runs the regular pipeline), or `{:ok, map}` for
      truncated-inline / file / cases where the byte-faithful path
      already has a complete `BodyStorage.storage_result()`
    * `content_type` — pulled from the headers map; `nil` if absent

  `headers_map` is the request- or response-headers map. Keys preserve
  original casing, so content-type / content-encoding hints are looked up
  case-insensitively (RFC 9110 §5.1). `nil` tee shapes as zero-length empty
  inline.
  """
  @spec to_recording_result(t() | nil, map()) ::
          {binary(), non_neg_integer(), {:ok, map()} | nil, String.t() | nil}
  def to_recording_result(nil, _headers_map), do: {<<>>, 0, nil, nil}

  def to_recording_result(%__MODULE__{} = tee, headers_map) do
    content_type = HeaderUtils.get_header_case_insensitive(headers_map, "content-type")
    content_encoding = HeaderUtils.get_header_case_insensitive(headers_map, "content-encoding")

    case finalize(tee) do
      {:inline, body, size, false} ->
        {body, size, nil, content_type}

      {:inline, body, size, true} ->
        storage = %{
          storage_type: detect_inline_storage_type(body),
          content: body,
          file_path: nil,
          content_type: content_type || "application/octet-stream",
          size: size,
          is_truncated: true,
          was_decompressed: false,
          content_encoding: content_encoding
        }

        {body, size, {:ok, storage}, content_type}

      {:file, path, size} ->
        {<<>>, size, {:ok, file_storage(path, size, false, content_type, content_encoding)},
         content_type}

      {:file_truncated, path, size} ->
        {<<>>, size, {:ok, file_storage(path, size, true, content_type, content_encoding)},
         content_type}

      {:discarded, size} ->
        {<<>>, size, nil, content_type}

      {:capture_failed, size} ->
        # A mid-stream file write failure lost the captured bytes. Pre-bake
        # a `:capture_failed` storage map (L1.5,
        # docs/design/WS_RECORDER_DROP_RETHINK.md): empty stored content with the
        # honest size AND an explicit marker, so the lost body is
        # distinguishable in the DB from a genuinely empty one — NOT a
        # truncated-inline map that claims an empty prefix was captured.
        Logger.warning(
          "[BodyTee] body capture failed mid-stream — recording #{size} byte(s) " <>
            "with no stored content (marked capture_failed)"
        )

        storage = %{
          storage_type: :capture_failed,
          content: nil,
          file_path: nil,
          content_type: content_type || "application/octet-stream",
          size: size,
          is_truncated: true,
          was_decompressed: false,
          content_encoding: content_encoding
        }

        {<<>>, size, {:ok, storage}, content_type}
    end
  end

  defp file_storage(path, size, truncated?, content_type, content_encoding) do
    %{
      storage_type: :file,
      content: nil,
      file_path: path,
      content_type: content_type || "application/octet-stream",
      size: size,
      is_truncated: truncated?,
      was_decompressed: false,
      content_encoding: content_encoding
    }
  end

  defp detect_inline_storage_type(body) when is_binary(body) do
    cond do
      String.contains?(body, <<0>>) -> :inline_binary
      TextCheck.printable?(body) -> :inline_text
      true -> :inline_binary
    end
  end
end
