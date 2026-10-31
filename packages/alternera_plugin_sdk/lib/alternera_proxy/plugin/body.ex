defmodule AlterneraProxy.Plugin.Body do
  @moduledoc """
  A body a pipeline holds, as the codecs hand it to the steps: in memory
  (`{:inline, binary}`) or spooled to a file in the body storage directory
  (`{:file, path, size}`, `Proxy.BodySpool`).

  The plugin callbacks keep taking and returning binaries: the runner reads
  a file-backed body inside the step's own process (`Pipelines.Runner`), so
  the exchange's process never holds it. A body no step changed goes on as
  the handle it came as.

  Whoever spooled a body releases it (`release/1`) once the exchange no
  longer needs it.
  """

  require Logger
  require Record

  Record.defrecordp(:file_info, Record.extract(:file_info, from_lib: "kernel/include/file.hrl"))

  @type t :: {:inline, binary()} | {:file, Path.t(), non_neg_integer()}

  @chunk_bytes 65_536

  # How often a reader refreshes a held file's modification time
  # (`keep_fresh/2`): far under `TempFileCleanup`'s one-hour age.
  @touch_interval_ms 60_000

  @doc "A binary or a body handle: what `wrap/1` takes."
  defguard is_body(term)
           when is_binary(term) or
                  (is_tuple(term) and tuple_size(term) == 2 and elem(term, 0) == :inline) or
                  (is_tuple(term) and tuple_size(term) == 3 and elem(term, 0) == :file)

  @doc "`body` as a handle: a binary becomes inline; a handle stays as it is."
  @spec wrap(binary() | t()) :: t()
  def wrap(body) when is_binary(body), do: {:inline, body}
  def wrap({:inline, body} = handle) when is_binary(body), do: handle
  def wrap({:file, _path, _size} = handle), do: handle

  @doc "Whether `term` is a body handle (not a bare binary)."
  @spec handle?(term()) :: boolean()
  def handle?({:inline, body}) when is_binary(body), do: true
  def handle?({:file, path, size}) when is_binary(path) and is_integer(size), do: true
  def handle?(_term), do: false

  @doc "Whether `body` is spooled to a file."
  @spec file?(term()) :: boolean()
  def file?({:file, _path, _size}), do: true
  def file?(_body), do: false

  @doc "The body's size in bytes."
  @spec size(t()) :: non_neg_integer()
  def size({:inline, body}), do: byte_size(body)
  def size({:file, _path, size}), do: size

  @doc """
  The whole body as a binary. Raises `File.Error` when a file body cannot
  be read: a spooled body that is gone is a bug in its owner's release. The
  caller bounds the read by checking `size/1` against its cap first.
  """
  @spec read(t()) :: binary()
  def read({:inline, body}), do: body
  def read({:file, path, _size}), do: File.read!(path)

  @doc "At most `max` bytes from the start of the body."
  @spec read_prefix(t(), non_neg_integer()) :: binary()
  def read_prefix({:inline, body}, max), do: binary_part(body, 0, min(byte_size(body), max))
  def read_prefix({:file, _path, _size}, 0), do: <<>>

  def read_prefix({:file, path, _size}, max) do
    File.open!(path, [:read, :binary, :raw], fn fd ->
      case :file.read(fd, max) do
        {:ok, bytes} -> bytes
        :eof -> <<>>
        {:error, reason} -> raise File.Error, reason: reason, action: "read file", path: path
      end
    end)
  end

  @doc """
  The body in chunks of `chunk_bytes` (64 KiB by default), the last one
  shorter; nothing for an empty body. A file is read as the stream is
  consumed, and kept fresh while it is (`keep_fresh/2`).
  """
  @spec stream(t(), pos_integer()) :: Enumerable.t()
  def stream(body, chunk_bytes \\ @chunk_bytes)

  def stream({:inline, body}, chunk_bytes) do
    Stream.unfold(body, fn
      <<>> -> nil
      rest when byte_size(rest) <= chunk_bytes -> {rest, <<>>}
      <<chunk::binary-size(^chunk_bytes), rest::binary>> -> {chunk, rest}
    end)
  end

  def stream({:file, path, _size}, chunk_bytes) do
    Stream.resource(
      fn -> {File.open!(path, [:read, :binary, :raw]), nil} end,
      fn {fd, touched_at} = acc ->
        case :file.read(fd, chunk_bytes) do
          {:ok, chunk} -> {[chunk], {fd, keep_fresh(path, touched_at)}}
          :eof -> {:halt, acc}
          {:error, reason} -> raise File.Error, reason: reason, action: "read file", path: path
        end
      end,
      fn {fd, _touched_at} -> File.close(fd) end
    )
  end

  @doc """
  Refreshes the modification time of a held file a reader is still
  sending, at most once a minute: `TempFileCleanup` takes a held file by
  its age, so a body written long ago and sent slowly (a client reading a
  large response at its own pace) must not look orphaned. `touched_at` is
  the monotonic time (ms) this returned last, nil before the first read,
  which touches at once. Returns the time of the last touch.
  """
  @spec keep_fresh(Path.t(), integer() | nil) :: integer()
  def keep_fresh(path, touched_at) do
    now = System.monotonic_time(:millisecond)

    if is_integer(touched_at) and now - touched_at < @touch_interval_ms do
      touched_at
    else
      touch(path)
      now
    end
  end

  # Sets the times of a file that exists; never creates one (`File.touch/1`
  # would bring a released file back, for the sweep to take an hour later).
  defp touch(path) do
    now = System.os_time(:second)

    case :file.write_file_info(path, file_info(atime: now, mtime: now), [{:time, :posix}]) do
      :ok ->
        :ok

      # Released already: the reader's open fd still reads it, and there
      # is nothing left for the sweep to take.
      {:error, :enoent} ->
        :ok

      {:error, reason} ->
        Logger.warning("Plugin.Body could not refresh #{path}: #{inspect(reason)}")
        :ok
    end
  end

  @doc """
  Removes a file body's file; a no-op for an inline body, nil and a file
  already gone. Any other failure is logged and `:ok` all the same: the
  `TempFileCleanup` sweep is the safety net.
  """
  @spec release(t() | nil) :: :ok
  def release({:file, path, _size}) do
    case File.rm(path) do
      :ok ->
        :ok

      {:error, :enoent} ->
        :ok

      {:error, reason} ->
        Logger.error("Plugin.Body could not remove #{path}: #{inspect(reason)}")
        :ok
    end
  end

  def release(_body), do: :ok

  @doc """
  A second name for a file body (a hard link beside it, same filesystem, no
  copy), so a reader that outlives the body's owner keeps the bytes after
  the owner's `release/1`: the recording of a rewritten body
  (`Streaming.Recording`). An inline body is returned as it is.
  """
  @spec link(t()) :: {:ok, t()} | {:error, File.posix()}
  def link({:inline, _body} = body), do: {:ok, body}

  def link({:file, path, size}) do
    link = "#{path}.link-#{System.unique_integer([:positive])}"

    case File.ln(path, link) do
      :ok -> {:ok, {:file, link, size}}
      {:error, reason} -> {:error, reason}
    end
  end

  @doc """
  The handle for a `Proxy.BodyTee.finalize/1` result. A failed file write
  is `{:error, :spool_failed}`; a capture that kept only part of the body
  (truncated or discarded) is `{:error, :incomplete}`; a capped file is
  removed with it.
  """
  @spec from_tee(
          {:inline, binary(), non_neg_integer(), boolean()}
          | {:file, String.t(), non_neg_integer()}
          | {:file_truncated, String.t(), non_neg_integer()}
          | {:discarded, non_neg_integer()}
          | {:capture_failed, non_neg_integer()}
        ) ::
          {:ok, t()} | {:error, :spool_failed | :incomplete}
  def from_tee({:inline, body, _size, false}), do: {:ok, {:inline, body}}
  def from_tee({:file, path, size}), do: {:ok, {:file, path, size}}
  def from_tee({:capture_failed, _size}), do: {:error, :spool_failed}
  def from_tee({:inline, _body, _size, true}), do: {:error, :incomplete}
  def from_tee({:discarded, _size}), do: {:error, :incomplete}

  def from_tee({:file_truncated, path, _size}) do
    _ = File.rm(path)
    {:error, :incomplete}
  end
end
