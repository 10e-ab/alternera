defmodule ReactiveProxy.Proxy.BodyTee do
  @moduledoc """
  Sink-only body capture for the byte-faithful forwarding paths.

  The byte-faithful paths (`ByteFaithfulForward` for HTTP/1.1 and
  `ByteFaithfulH2Forward` for HTTP/2) forward bytes to the peer via direct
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
        {:discarded, size}           -> ...      # nothing captured
      end

  On crash paths where `finalize/1` is not reached, call `discard/1` to
  close any open file descriptor and remove the partial file.
  """

  require Logger

  alias ReactiveProxy.BodyStorage

  @type on_overflow :: :spill_to_file | :truncate | :discard

  @type result ::
          {:inline, binary(), non_neg_integer(), boolean()}
          | {:file, String.t(), non_neg_integer()}
          | {:discarded, non_neg_integer()}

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
    acc: [],
    acc_size: 0,
    total_size: 0,
    truncated?: false
  ]

  @type t :: %__MODULE__{
          mode: :memory | :file | :discard,
          on_overflow: on_overflow(),
          threshold: non_neg_integer(),
          tenant_id: String.t() | nil,
          record_id: String.t() | nil,
          url: String.t() | nil,
          content_type: String.t() | nil,
          file_path: String.t() | nil,
          fd: :file.io_device() | nil,
          acc: iodata(),
          acc_size: non_neg_integer(),
          total_size: non_neg_integer(),
          truncated?: boolean()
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
        %__MODULE__{
          mode: :memory,
          on_overflow: mode,
          threshold: Keyword.get(opts, :threshold, BodyStorage.inline_threshold()),
          tenant_id: Keyword.get(opts, :tenant_id),
          record_id: Keyword.get(opts, :record_id),
          url: Keyword.get(opts, :url),
          content_type: Keyword.get(opts, :content_type)
        }
    end
  end

  @doc """
  Append bytes to the capture. Always updates `total_size`. Below the
  threshold the bytes are appended to the in-memory accumulator. At the
  threshold boundary the tee transitions to its overflow mode (`:file`
  for `:spill_to_file`, marks `truncated?` for `:truncate`, no-op for
  `:discard`).
  """
  @spec capture(t(), binary() | iodata()) :: t()
  def capture(tee, bytes) when is_binary(bytes), do: capture_binary(tee, bytes)

  def capture(tee, iodata) do
    capture_binary(tee, IO.iodata_to_binary(iodata))
  end

  defp capture_binary(tee, <<>>), do: tee

  defp capture_binary(%__MODULE__{mode: :discard, total_size: total} = tee, bytes) do
    %{tee | total_size: total + byte_size(bytes)}
  end

  defp capture_binary(%__MODULE__{mode: :file, fd: fd, total_size: total} = tee, bytes) do
    case IO.binwrite(fd, bytes) do
      :ok ->
        %{tee | total_size: total + byte_size(bytes)}

      {:error, reason} ->
        Logger.error(
          "[BodyTee] file write failed for #{tee.file_path}: #{inspect(reason)} — falling back to truncate"
        )

        # Close the broken FD and degrade to truncate mode so we don't keep
        # trying to write. The bytes already on disk are preserved as a
        # partial recording — we don't unlink, since the caller may want
        # whatever managed to land. total_size still reflects true size.
        _ = File.close(fd)
        %{tee | mode: :memory, fd: nil, truncated?: true, total_size: total + byte_size(bytes)}
    end
  end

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
          | acc: [tee.acc, bytes],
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
          | acc: if(room > 0, do: [tee.acc, prefix], else: tee.acc),
            acc_size: tee.acc_size + room,
            total_size: new_total
        }

        handle_overflow(tee, suffix)
    end
  end

  defp handle_overflow(%__MODULE__{on_overflow: :truncate} = tee, _suffix) do
    %{tee | truncated?: true}
  end

  defp handle_overflow(%__MODULE__{on_overflow: :spill_to_file} = tee, suffix) do
    case open_overflow_file(tee) do
      {:ok, fd, path} ->
        # Flush the in-memory accumulator (which is now exactly `threshold`
        # bytes) to the file, then write the suffix that triggered overflow.
        with :ok <- IO.binwrite(fd, tee.acc),
             :ok <- IO.binwrite(fd, suffix) do
          %{tee | mode: :file, fd: fd, file_path: path, acc: [], acc_size: 0}
        else
          {:error, reason} ->
            Logger.error(
              "[BodyTee] failed to write to overflow file #{path}: #{inspect(reason)} — degrading to truncate"
            )

            _ = File.close(fd)
            _ = File.rm(path)
            %{tee | truncated?: true}
        end

      {:error, reason} ->
        Logger.error(
          "[BodyTee] failed to open overflow file: #{inspect(reason)} — degrading to truncate"
        )

        %{tee | truncated?: true}
    end
  end

  defp open_overflow_file(tee) do
    path =
      BodyStorage.generate_file_path(
        tee.record_id || "no_record",
        tee.tenant_id,
        tee.url || "",
        tee.content_type || "application/octet-stream"
      )

    case File.open(path, [:write, :binary, :raw]) do
      {:ok, fd} -> {:ok, fd, path}
      {:error, reason} -> {:error, reason}
    end
  rescue
    e ->
      Logger.error(
        "[BodyTee] generate_file_path/open raised: #{Exception.format(:error, e, __STACKTRACE__)}"
      )

      {:error, :path_generation_failed}
  end

  @doc """
  Finalize the capture. Closes the file descriptor if one was opened.
  Returns one of:

    * `{:inline, body, total_size, truncated?}`
    * `{:file, path, total_size}`
    * `{:discarded, total_size}`
  """
  @spec finalize(t()) :: result()
  def finalize(%__MODULE__{mode: :discard, total_size: total}) do
    {:discarded, total}
  end

  def finalize(%__MODULE__{mode: :file, fd: fd, file_path: path, total_size: total}) do
    _ = File.close(fd)
    {:file, path, total}
  end

  def finalize(%__MODULE__{mode: :memory} = tee) do
    {:inline, IO.iodata_to_binary(tee.acc), tee.total_size, tee.truncated?}
  end

  @doc """
  Release any open file descriptor and remove the partial file. Use on
  crash / abort paths where `finalize/1` is not reached.
  """
  @spec discard(t()) :: :ok
  def discard(%__MODULE__{mode: :file, fd: fd, file_path: path}) do
    _ = File.close(fd)
    _ = File.rm(path)
    :ok
  end

  def discard(%__MODULE__{}), do: :ok
end
