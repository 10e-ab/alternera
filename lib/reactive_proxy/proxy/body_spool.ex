defmodule ReactiveProxy.Proxy.BodySpool do
  @moduledoc """
  Holds a body a pipeline takes while its steps run: in memory up to the
  exchange's spool threshold, past it in one file in the body storage
  directory. The read-back side of `Proxy.BodyTee`'s spill path.

  The file is the tenant's date directory's
  (`BodyStorage.generate_file_path/4`), named `<exchange>-held-<side>_…`, so
  partition and tenant cleanup take it with the recorded bodies and the
  recorder's `-rewritten-` copies never collide with it. It is written
  as it is fed, without a cipher. Its mode is set to `0600` right after
  `File.open/2` creates it (with the umask's mode: Erlang cannot create a
  file with a given one) and before the first byte is written, so a
  permissive umask leaves an empty file briefly readable; restrict the
  body storage directory itself to the proxy's user. A held body spools whatever the tenant's
  `save_large_payload_to_file_domains` say: the domains decide where a
  recorded body goes, not whether a held one spills.

  `to_body/1` gives a `Pipelines.Body`: inline at or under the threshold,
  the file over it. Its owner releases it (`Pipelines.Body.release/1`);
  a spool given up before that is `discard/1`ed.

  Spilling emits `[:reactive_proxy, :body_spool, :spilled]` (measurement
  `threshold`, metadata `record_id`, `path`, `tenant_id`).

  A spool that cannot write (a full disk, an unwritable directory) fails
  the `feed/2` that hit it with `{:error, :spool_failed, recovered}`,
  logged, its partial file removed; the caller bypasses the phase with
  reason `"spool failed"` and sends the bytes on untouched, which it can
  when the failure came at the spill (`recovered` holds them).
  """

  require Logger

  alias ReactiveProxy.Pipelines.Body
  alias ReactiveProxy.Proxy.BodyTee
  alias ReactiveProxy.Settings

  @enforce_keys [:tee, :record_id]
  defstruct [:tee, :record_id]

  @type side :: :request | :response | :call
  @type t :: %__MODULE__{tee: BodyTee.t(), record_id: String.t()}

  @doc """
  The exchange's spool threshold: a Configuration step's
  `spool_threshold_bytes` (the `directives` of the exchange's
  `ExchangeMetadata`, merged from the matched pipelines) when one set it,
  else the tenant's
  (`Settings.get_spool_threshold_bytes/1`). Every codec reads it here.
  """
  @spec threshold(map() | nil, String.t() | nil) :: pos_integer()
  def threshold(%{directives: %{spool_threshold_bytes: bytes}}, _tenant_id)
      when is_integer(bytes),
      do: bytes

  def threshold(_metadata, tenant_id), do: Settings.get_spool_threshold_bytes(tenant_id)

  @doc """
  A new, empty spool. Options: `:exchange_id` and `:side` (the record id
  `"<exchange_id>-held-<side>"`), `:threshold` (bytes kept in memory),
  `:tenant_id`, `:url` and `:content_type` (the file's directory, name and
  extension). An `:exchange_id` with a `_` raises `ArgumentError`: the
  sweep could never match its file (`held_file?/1`).
  """
  @spec open(keyword()) :: t()
  def open(opts) do
    exchange_id = Keyword.fetch!(opts, :exchange_id)

    if is_binary(exchange_id) and String.contains?(exchange_id, "_"),
      do: raise(ArgumentError, "a spool's exchange id has no `_`: #{inspect(exchange_id)}")

    record_id = "#{exchange_id}-held-#{Keyword.fetch!(opts, :side)}"

    tee =
      BodyTee.init(
        on_overflow: :spill_to_file,
        threshold: Keyword.fetch!(opts, :threshold),
        record_id: record_id,
        tenant_id: Keyword.get(opts, :tenant_id),
        url: Keyword.get(opts, :url) || "",
        content_type: Keyword.get(opts, :content_type) || "application/octet-stream",
        file_mode: 0o600
      )

    %__MODULE__{tee: tee, record_id: record_id}
  end

  # `<exchange>-held-<side>` and the suffixes the codecs add to a side
  # (`-raw`, `-decoded`, `-entity`), then `generate_file_path/4`'s `_`
  # before the URL's endpoint. The record id has no `_`, so a recorded
  # body whose endpoint happens to contain `-held-` never matches. That
  # rests on every `:exchange_id` passed to `open/1` being a UUID (the
  # codecs' record ids and `ForwardCall`'s `Uniq.UUID.uuid7/0`): an id
  # with a `_` would make its spool files unsweepable.
  @held_file ~r/\A[^_]*-held-(?:request|response|call)(?:-raw|-decoded|-entity)?_/

  @doc """
  Whether `path` names a spool's file (or a `Pipelines.Body.link/1` of
  one): what `TempFileCleanup` may sweep.
  """
  @spec held_file?(Path.t()) :: boolean()
  def held_file?(path), do: Regex.match?(@held_file, Path.basename(path))

  @doc """
  Appends `bytes`. `{:error, :spool_failed, recovered}` when the file could
  not be opened or written; the partial file is gone and the spool is
  spent. `recovered` is every byte fed so far when the failure came at the
  spill (the file could not be opened: they were all still in memory), so
  the caller can send them on untouched; nil when a write to an open file
  failed and the bytes already written are lost.
  """
  @spec feed(t(), iodata()) :: {:ok, t()} | {:error, :spool_failed, binary() | nil}
  def feed(%__MODULE__{tee: before} = spool, bytes) do
    tee = BodyTee.capture(before, bytes)

    # A spill-to-file tee is truncated only when its file failed: it
    # degrades instead of raising (`BodyTee.capture/2`).
    if tee.truncated? or tee.capture_failed? do
      Logger.error(
        "Body spool failed for #{spool.record_id}: the held body could not be " <>
          "written to the body storage directory; the phase is bypassed"
      )

      BodyTee.discard(tee)
      {:error, :spool_failed, recovered(before, bytes)}
    else
      if tee.mode == :file and before.mode != :file, do: spilled(spool, tee)
      {:ok, %{spool | tee: tee}}
    end
  end

  defp recovered(%BodyTee{mode: :memory, acc: acc}, bytes), do: IO.iodata_to_binary([acc, bytes])
  defp recovered(_tee, _bytes), do: nil

  # The moment a held body moves to disk: an operator sees how often
  # bodies spool, a test sees the file.
  defp spilled(spool, tee) do
    :telemetry.execute(
      [:reactive_proxy, :body_spool, :spilled],
      %{threshold: tee.threshold},
      %{record_id: spool.record_id, path: tee.file_path, tenant_id: tee.tenant_id}
    )
  end

  @doc "The bytes fed so far."
  @spec size(t()) :: non_neg_integer()
  def size(%__MODULE__{tee: tee}), do: tee.total_size

  @doc "Whether the spool has spilled to its file."
  @spec spilled?(t()) :: boolean()
  def spilled?(%__MODULE__{tee: tee}), do: tee.mode == :file

  @doc """
  The body fed, closing the file: `{:inline, bytes}` at or under the
  threshold, `{:file, path, size}` over it.
  """
  @spec to_body(t()) :: {:ok, Body.t()} | {:error, :spool_failed}
  def to_body(%__MODULE__{tee: tee}) do
    case tee |> BodyTee.finalize() |> Body.from_tee() do
      {:ok, body} -> {:ok, body}
      {:error, _reason} -> {:error, :spool_failed}
    end
  end

  @doc "Gives the spool up: closes and removes its file, if it has one."
  @spec discard(t()) :: :ok
  def discard(%__MODULE__{tee: tee}), do: BodyTee.discard(tee)
end
