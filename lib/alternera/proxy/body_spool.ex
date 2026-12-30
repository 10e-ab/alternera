defmodule Alternera.Proxy.BodySpool do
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

  `to_body/1` gives a `Plugin.Body`: inline at or under the threshold,
  the file over it. Its owner releases it (`Plugin.Body.release/1`);
  a spool given up before that is `discard/1`ed.

  A spool that keeps a body for the recording alone (a streamed rewrite's
  body as sent) is opened with `:max_size`, the tenant's recording limit:
  past it the file stops growing and the rest is only counted, as the
  codec's own capture does (`BodyTee`), and `to_recorded_body/1` gives the
  cut file with the whole body's size. A spool a step will read has no
  cap: the steps need the whole body.

  Spilling emits `[:alternera, :body_spool, :spilled]` (measurement
  `threshold`, metadata `record_id`, `path`, `tenant_id`).

  A spool that cannot write (a full disk, an unwritable directory) fails
  the `feed/2` that hit it with `{:error, :spool_failed, recovered}`,
  logged, its partial file removed; the caller bypasses the phase with
  reason `"spool failed"` and sends the bytes on untouched, which it can
  when the failure came at the spill (`recovered` holds them).

  Its file claims its bytes from the instance's disk budget
  (`Proxy.HeldDiskBudget.grow/3`) as it grows: at the spill what the file
  holds then, else before each write what it will hold, a step at a time or
  what is left of the body's declared length (`:declared`) when that is
  less. Only the spill writes before it claims, at most the spill
  threshold and one chunk, since the file has no name before it. A claim
  that does not fit fails a spool the steps read with `{:error,
  :disk_budget, recovered}`, the file removed as for a failed write; a
  spool that keeps a body for the recording alone (`:recording`) stops
  writing there instead and keeps the start it has, as at its cap, its
  file's unclaimed bytes counted anyway (`HeldDiskBudget.count/3`). The
  claim goes back when the spool is discarded or its body released
  (`release_body/2`), or once its file is gone.

  A spool opened with `:memory_claim` (`{claim, bytes}`, a claim on
  `Proxy.HeldBytesBudget` and what it holds) grows that claim before it
  keeps bytes in memory past it (`HeldBytesBudget.grow/2`): a held body of
  unknown length claims a first step (`first_memory_step/1`) rather than
  its whole threshold (`BodyRewrite.claim_hold/2`). A step the budget
  refuses spills the spool to its file at once (`BodyTee.spill_at/2`), and
  the bytes claim from the disk budget as any spill's do. The claim stays
  its owner's to release.
  """

  require Logger

  alias Alternera.BodyStorage
  alias Alternera.Plugin.Body
  alias Alternera.Proxy.BodyTee
  alias Alternera.Proxy.HeldBytesBudget
  alias Alternera.Proxy.HeldDiskBudget
  alias Alternera.Settings

  # A held body of unknown length claims memory from the held-bytes budget
  # a step at a time: this much first, then as much again as it has, at
  # most `@memory_max_step` a step, never past the threshold.
  @memory_first_step 65_536
  @memory_max_step 1_048_576

  # What a spool of `open_edited/2` or `open_encoded/1` keeps in memory at
  # most. An edited spool's is the chunk a step writes at a time, which
  # the step's claim on the held-bytes budget counts (`Plugins.Script`'s
  # `file_claim_bytes/1`); an encoded spool's is claimed by nobody, a
  # bounded 64 KiB per body compressed again.
  @edited_threshold 64 * 1024

  @enforce_keys [:tee, :record_id]
  defstruct [
    :tee,
    :record_id,
    :touched_at,
    :declared,
    :disk_budget,
    :memory_claim,
    claimed: 0,
    memory_claimed: 0,
    recording?: false
  ]

  @type side :: :request | :response | :call
  @type t :: %__MODULE__{
          tee: BodyTee.t(),
          record_id: String.t(),
          touched_at: integer() | nil,
          declared: non_neg_integer() | nil,
          claimed: non_neg_integer(),
          recording?: boolean(),
          disk_budget: atom(),
          memory_claim: HeldBytesBudget.claim(),
          memory_claimed: non_neg_integer()
        }

  @doc """
  What a held body of unknown length claims from the held-bytes budget
  before its first byte, at most its threshold; `feed/2` claims the rest a
  step at a time (`:memory_claim`).
  """
  @spec first_memory_step(non_neg_integer()) :: non_neg_integer()
  def first_memory_step(threshold), do: min(threshold, @memory_first_step)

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
  The `:max_size` of a spool that keeps a body as sent for the recording:
  the tenant's recording limit (`body_max_size_bytes`), past which the
  recorder keeps a body's start anyway (`RewrittenBodies.store/5`); nil,
  no cap, when the limit is 0 or there is no tenant.
  """
  @spec recording_limit(String.t() | nil) :: pos_integer() | nil
  def recording_limit(nil), do: nil

  def recording_limit(tenant_id) do
    case Settings.get_storage_setting(tenant_id, :body_max_size_bytes) do
      limit when is_integer(limit) and limit > 0 -> limit
      _none -> nil
    end
  end

  @doc """
  A new, empty spool. Options: `:exchange_id` and `:side` (the record id
  `"<exchange_id>-held-<side>"`), `:threshold` (bytes kept in memory),
  `:tenant_id`, `:url` and `:content_type` (the file's directory, name and
  extension), `:max_size` (the most bytes kept, nil or 0 for all of
  them), `:declared` (the body's declared length, claimed from the disk
  budget at once when the spool spills), `:memory_claim` (the held-bytes
  claim it grows, above) and `:recording` (true for a spool
  that keeps a body for the recording alone: a full disk budget stops it
  instead of failing it). `:disk_budget` names the budget it claims from,
  `Proxy.HeldDiskBudget` by default (a test's own instance). An
  `:exchange_id` with a `_`, or a `:side` that is not one of the sides
  `BodyStorage.held_file?/1` names, raises `ArgumentError`: the sweep
  could never match its file.
  """
  @spec open(keyword()) :: t()
  def open(opts) do
    exchange_id = Keyword.fetch!(opts, :exchange_id)

    if is_binary(exchange_id) and String.contains?(exchange_id, "_"),
      do: raise(ArgumentError, "a spool's exchange id has no `_`: #{inspect(exchange_id)}")

    side = Keyword.fetch!(opts, :side)

    # The side as the sweep reads it, behind a stand-in exchange id: one
    # list of sides, `BodyStorage.held_file?/1`'s.
    unless sweepable_side?(side),
      do: raise(ArgumentError, "a spool's side is not one held_file?/1 names: #{inspect(side)}")

    record_id = "#{exchange_id}-held-#{side}"

    tee =
      BodyTee.init(
        on_overflow: :spill_to_file,
        threshold: Keyword.fetch!(opts, :threshold),
        record_id: record_id,
        tenant_id: Keyword.get(opts, :tenant_id),
        url: Keyword.get(opts, :url) || "",
        content_type: Keyword.get(opts, :content_type) || "application/octet-stream",
        max_size: Keyword.get(opts, :max_size),
        file_mode: 0o600,
        counted: false
      )

    %__MODULE__{
      tee: tee,
      record_id: record_id,
      declared: declared(opts),
      memory_claim: memory_claim(opts),
      memory_claimed: memory_claimed(opts),
      recording?: Keyword.get(opts, :recording, false) == true,
      disk_budget: Keyword.get(opts, :disk_budget, HeldDiskBudget)
    }
  end

  defp memory_claim(opts) do
    case Keyword.get(opts, :memory_claim) do
      {claim, _claimed} -> claim
      nil -> nil
    end
  end

  defp memory_claimed(opts) do
    case Keyword.get(opts, :memory_claim) do
      {_claim, claimed} -> claimed
      nil -> 0
    end
  end

  defp declared(opts) do
    case Keyword.get(opts, :declared) do
      n when is_integer(n) and n > 0 -> n
      _none -> nil
    end
  end

  defp sweepable_side?(side) when is_atom(side) and not is_nil(side),
    do: sweepable_side?(Atom.to_string(side))

  defp sweepable_side?(side) when is_binary(side),
    do: not String.contains?(side, "_") and BodyStorage.held_file?("0-held-#{side}_")

  defp sweepable_side?(_side), do: false

  @doc """
  Appends `bytes`. `{:error, :spool_failed, recovered}` when the file could
  not be opened or written; the partial file is gone and the spool is
  spent. `recovered` is every byte fed so far when the failure came at the
  spill (the file could not be opened: they were all still in memory), so
  the caller can send them on untouched; nil when a write to an open file
  failed and the bytes already written are lost.
  """
  @spec feed(t(), iodata()) ::
          {:ok, t()} | {:error, :spool_failed | :disk_budget, binary() | nil}
  def feed(%__MODULE__{} = spool, bytes) do
    %__MODULE__{tee: before} = spool = claim_memory(spool, bytes)

    case claim_ahead(spool, bytes) do
      {:ok, spool} -> write(spool, before, bytes)
      :refused -> over_budget(spool, before, bytes)
    end
  end

  defp write(spool, before, bytes) do
    tee = BodyTee.capture(before, bytes)

    # A spill-to-file tee is truncated only when its file failed: it
    # degrades instead of raising (`BodyTee.capture/2`). A spool whose
    # `:max_size` is under the threshold truncates in memory instead
    # (`on_overflow: :truncate`), which is the cap at work, not a failure.
    if tee.capture_failed? or (tee.truncated? and tee.on_overflow == :spill_to_file) do
      Logger.error(
        "Body spool failed for #{spool.record_id}: the held body could not be " <>
          "written to the body storage directory; the phase is bypassed"
      )

      BodyTee.discard(tee)
      HeldDiskBudget.release(tee.file_path, spool.disk_budget)
      {:error, :spool_failed, recovered(before, bytes)}
    else
      spool = %{spool | tee: tee}

      if tee.mode == :file and before.mode != :file do
        spilled(spool, tee)

        case claim_to(spool, tee.total_size) do
          {:ok, spool} -> {:ok, spool}
          :refused -> over_budget(spool, before, bytes)
        end
      else
        {:ok, spool}
      end
    end
  end

  # The memory the bytes take while the spool is in memory, claimed from
  # the held-bytes budget before they are kept: past what the claim has, a
  # step more. A step the budget refuses spills the spool at once, so the
  # bytes go to the file and claim from the disk budget instead
  # (`claim_ahead/2`); with that full too the spool fails as for any full
  # disk budget. The claim is the codec's to release; the spool only grows
  # it.
  defp claim_memory(%__MODULE__{memory_claim: nil} = spool, _bytes), do: spool

  defp claim_memory(
         %__MODULE__{tee: %BodyTee{mode: :memory, truncated?: false} = tee} = spool,
         bytes
       ) do
    need = min(tee.acc_size + IO.iodata_length(bytes), tee.threshold)

    if need <= spool.memory_claimed,
      do: spool,
      else: grow_memory(spool, tee, need)
  end

  defp claim_memory(spool, _bytes), do: spool

  defp grow_memory(%__MODULE__{memory_claimed: claimed} = spool, tee, need) do
    step = claimed |> max(@memory_first_step) |> min(@memory_max_step)
    target = (claimed + step) |> max(need) |> min(tee.threshold)

    case HeldBytesBudget.grow(spool.memory_claim, target - claimed) do
      :ok ->
        %{spool | memory_claimed: target}

      {:error, :budget_exhausted} ->
        Logger.info(
          "Body spool #{spool.record_id} spills at #{tee.acc_size} bytes: the held-bytes " <>
            "budget has no room for more of it in memory"
        )

        %{spool | tee: BodyTee.spill_at(tee, tee.acc_size)}
    end
  end

  # A file already open: what it will hold after this write, claimed
  # before the write.
  defp claim_ahead(%__MODULE__{tee: %BodyTee{mode: :file, total_size: total}} = spool, bytes),
    do: claim_to(spool, total + IO.iodata_length(bytes))

  defp claim_ahead(spool, _bytes), do: {:ok, spool}

  # Claims up to `need` bytes: a step past what is claimed, or what is left
  # of a declared length when that is less, so a small declared body claims
  # its own size. Never a declared length at once: the sender says it, and
  # may send none of it while the claim keeps other bodies out.
  defp claim_to(%__MODULE__{claimed: claimed} = spool, need) when need <= claimed,
    do: {:ok, spool}

  defp claim_to(%__MODULE__{tee: tee} = spool, need) do
    step = HeldDiskBudget.step_bytes()
    ahead = if spool.declared, do: min(step, spool.declared - spool.claimed), else: step
    want = max(need - spool.claimed, ahead)

    case HeldDiskBudget.grow(tee.file_path, want, spool.disk_budget) do
      :ok -> {:ok, %{spool | claimed: spool.claimed + want}}
      {:error, :budget_exhausted} -> :refused
    end
  end

  # A spool kept for the recording alone stops where it is, as at its cap,
  # the bytes refused not written; one the steps read gives up. What its
  # file holds and has not claimed (the start the spill wrote before it
  # could claim) is counted all the same (`HeldDiskBudget.count/3`): it is
  # on disk, kept for the recording.
  defp over_budget(%__MODULE__{recording?: true, tee: tee} = spool, _before, _bytes) do
    Logger.warning(
      "Body spool #{spool.record_id} stopped at #{tee.total_size} bytes: the disk " <>
        "budget for held bodies is full; the recording keeps the start"
    )

    spool =
      case tee.total_size - spool.claimed do
        unclaimed when unclaimed > 0 and is_binary(tee.file_path) ->
          HeldDiskBudget.count(tee.file_path, unclaimed, spool.disk_budget)
          %{spool | claimed: tee.total_size}

        _claimed ->
          spool
      end

    {:ok, %{spool | tee: BodyTee.stop_here(tee)}}
  end

  defp over_budget(%__MODULE__{tee: tee} = spool, before, bytes) do
    Logger.error(
      "Body spool failed for #{spool.record_id}: the disk budget for held bodies " <>
        "is full; the body is not held"
    )

    BodyTee.discard(tee)
    HeldDiskBudget.release(tee.file_path, spool.disk_budget)
    {:error, :disk_budget, recovered(before, bytes)}
  end

  defp recovered(%BodyTee{mode: :memory, acc: acc}, bytes), do: IO.iodata_to_binary([acc, bytes])
  defp recovered(_tee, _bytes), do: nil

  # The moment a held body moves to disk: an operator sees how often
  # bodies spool, a test sees the file.
  defp spilled(spool, tee) do
    :telemetry.execute(
      [:alternera, :body_spool, :spilled],
      %{threshold: tee.threshold},
      %{record_id: spool.record_id, path: tee.file_path, tenant_id: tee.tenant_id}
    )
  end

  @doc """
  Refreshes the file's modification time, at most once a minute
  (`Plugin.Body.keep_fresh/2`), for a spool whose stream is open but
  whose filters let nothing out of the last piece: no write moved the time,
  and `TempFileCleanup` takes a held file by its age. A spool still in
  memory has no file and is returned as it is.
  """
  @spec keep_fresh(t()) :: t()
  def keep_fresh(%__MODULE__{tee: %BodyTee{mode: mode, file_path: path}} = spool)
      when mode in [:file, :capped],
      do: %{spool | touched_at: Body.keep_fresh(path, spool.touched_at)}

  def keep_fresh(%__MODULE__{} = spool), do: spool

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

  @doc """
  The body fed, closing the file, for the recorder: `{:ok, body, size}`,
  the body as `to_body/1` gives it and the bytes fed in all. A spool
  opened with `:max_size` that went past it gives the file (or the bytes
  in memory) cut at the cap with the whole body's size, so the recorder
  keeps its start as it keeps any body over the recording limit
  (`RewrittenBodies.store/5`); `to_body/1` would give such a spool up as
  incomplete.
  """
  @spec to_recorded_body(t()) :: {:ok, Body.t(), non_neg_integer()} | {:error, :spool_failed}
  def to_recorded_body(%__MODULE__{tee: tee}) do
    case BodyTee.finalize(tee) do
      {:file_truncated, path, total} ->
        {:ok, {:file, path, tee.max_size}, total}

      {:inline, bytes, total, true} ->
        {:ok, {:inline, bytes}, total}

      result ->
        case Body.from_tee(result) do
          {:ok, body} -> {:ok, body, Body.size(body)}
          {:error, _reason} -> {:error, :spool_failed}
        end
    end
  end

  @doc """
  A spool for a body a step writes a piece at a time
  (`Plugin.Host.open_body_spool/2`): opened from the held body's spool
  options (`opts`, the runner's `body_spool`, `Streaming.BodyRewrite.run_opts/2`)
  with the side `<side>-edited-<name>`, which `BodyStorage.held_file?/1`
  sweeps and `BodyStorage.edited_file?/1` tells the runner a step made
  (`Pipelines.Runner`'s `note_made/3`). The held body's own claim on the
  held-bytes budget, its length and its recording cap are its, not the
  step's: the new spool claims its disk as it grows, and keeps at most
  64 KiB in memory (the held body's threshold if
  lower), which the step's own claim counts: past that it spills to its
  file, so an output just under a large threshold does not sit unclaimed
  in the step's process. `{:error, message}` without options (no body phase that
  spools) or with a name the sweep could not match.
  """
  @spec open_edited(keyword() | nil, String.t()) :: {:ok, t()} | {:error, String.t()}
  def open_edited(opts, name) when is_list(opts) and is_binary(name) do
    if Regex.match?(~r/\A\d+\z/, name) do
      {:ok, open_derived(opts, "edited-#{name}")}
    else
      {:error, "a step's spool name is digits, not #{inspect(name)}"}
    end
  end

  def open_edited(_opts, _name), do: {:error, "no body spool outside a body phase that spools"}

  @doc """
  A spool for a body the codec compresses again as it reads it
  (`Streaming.BodyRewrite`'s `encode/3`): opened from the held body's spool
  options as `open_edited/2` opens one, with the side
  `<side>-encoded-N` (`N` from `System.unique_integer/1`), which
  `BodyStorage.held_file?/1` sweeps, its threshold capped at 64 KiB: the
  output past that goes to the file, unclaimed bytes in the codec's process
  never more than that.
  """
  @spec open_encoded(keyword()) :: t()
  def open_encoded(opts) when is_list(opts),
    do: open_derived(opts, "encoded-#{System.unique_integer([:positive])}")

  # A held body's spool options for a file derived from it: its claims,
  # length and recording cap are the held body's, not the new file's.
  defp open_derived(opts, suffix) do
    opts
    |> Keyword.drop([:max_size, :recording, :declared, :memory_claim])
    |> Keyword.update!(:threshold, &min(&1, @edited_threshold))
    |> Keyword.put(:side, "#{Keyword.fetch!(opts, :side)}-#{suffix}")
    |> open()
  end

  @doc """
  `feed/2` for a spool of `open_edited/2`, its failure as
  `Plugin.Host.write_body_spool/2` gives one: the spool is spent, its file
  gone, and the bytes it held are not given back.
  """
  @spec write_edited(t(), iodata()) ::
          {:ok, t()} | {:error, :disk_budget | :spool_failed, String.t()}
  def write_edited(spool, bytes) do
    case feed(spool, bytes) do
      {:ok, spool} ->
        {:ok, spool}

      {:error, :disk_budget, _recovered} ->
        {:error, :disk_budget, "the disk budget for held bodies has no room for the body"}

      {:error, :spool_failed, _recovered} ->
        {:error, :spool_failed, "the body could not be written to the body storage directory"}
    end
  end

  @doc "`to_body/1` for a spool of `open_edited/2`, its failure with a message."
  @spec close_edited(t()) :: {:ok, Body.t()} | {:error, :spool_failed, String.t()}
  def close_edited(spool) do
    case to_body(spool) do
      {:ok, body} ->
        {:ok, body}

      {:error, :spool_failed} ->
        Logger.error("Body spool #{spool.record_id} could not be closed; the body is lost")
        {:error, :spool_failed, "the body could not be written to the body storage directory"}
    end
  end

  @doc """
  Removes the file a spool `open_edited(opts, name)` opened left behind,
  with its disk claim: the spool's process ended before it closed or
  discarded it. The file is found by its record id in the tenant's date
  directory (`BodyStorage.generate_file_path/4`); none there is fine. The
  name is digits, as `open_edited/2` requires, so it cannot widen the
  glob; another is logged and removes nothing.
  """
  @spec remove_edited(keyword() | nil, String.t()) :: :ok
  def remove_edited(opts, name) when is_list(opts) and is_binary(name) do
    if Regex.match?(~r/\A\d+\z/, name) do
      remove_edited_file(opts, name)
    else
      Logger.warning("Not removing a body spool named #{inspect(name)}: a spool name is digits")
    end

    :ok
  end

  def remove_edited(_opts, _name), do: :ok

  defp remove_edited_file(opts, name) do
    record_id =
      "#{Keyword.fetch!(opts, :exchange_id)}-held-#{Keyword.fetch!(opts, :side)}-edited-#{name}"

    budget = Keyword.get(opts, :disk_budget, HeldDiskBudget)
    today = Date.utc_today()

    # The file is dated when it spilled: today, or yesterday past midnight.
    for date <- [today, Date.add(today, -1)],
        path <-
          Path.wildcard(
            Path.join(
              BodyStorage.date_dir(Keyword.get(opts, :tenant_id), date),
              record_id <> "_*"
            )
          ) do
      case File.rm(path) do
        :ok -> :ok
        {:error, :enoent} -> :ok
        {:error, reason} -> Logger.error("Removing #{path} failed: #{inspect(reason)}")
      end

      HeldDiskBudget.release(path, budget)
    end
  end

  @doc """
  Feeds `bytes` (a binary, or an enumerable of binaries fed one at a
  time) and closes the file: the body (`to_body/1`), or `{:error, cause}`
  (`:spool_failed`, `:disk_budget`) with the spool given up, its partial
  file and its disk claim gone. For a body whose bytes are all in hand, or
  streamed from where they are, as the runner's copy of a body a step left
  is.
  """
  @spec write_all(t(), binary() | Enumerable.t()) ::
          {:ok, Body.t()} | {:error, :spool_failed | :disk_budget}
  def write_all(%__MODULE__{} = spool, bytes) when is_binary(bytes), do: write_all(spool, [bytes])

  def write_all(%__MODULE__{} = spool, chunks) do
    fed =
      Enum.reduce_while(chunks, {:ok, spool}, fn chunk, {:ok, spool} ->
        case feed(spool, chunk) do
          {:ok, spool} -> {:cont, {:ok, spool}}
          # `feed/2` removed the partial file and gave its claim back.
          {:error, cause, _recovered} -> {:halt, {:error, cause}}
        end
      end)

    with {:ok, spool} <- fed do
      case to_body(spool) do
        {:ok, body} ->
          {:ok, body}

        {:error, :spool_failed} ->
          Logger.error("Body spool #{spool.record_id} could not be closed; it is given up")
          discard(spool)
          {:error, :spool_failed}
      end
    end
  end

  @doc "Gives the spool up: closes and removes its file, if it has one, and its disk claim."
  @spec discard(t()) :: :ok
  def discard(%__MODULE__{tee: tee} = spool) do
    BodyTee.discard(tee)
    HeldDiskBudget.release(tee.file_path, spool.disk_budget)
  end

  @doc """
  Releases a body a spool gave (`to_body/1`): a file's removed and its
  claim on the disk budget given back at once (`Proxy.HeldDiskBudget`),
  where the budget's sweep would find it gone only on its next pass.
  """
  @spec release_body(Body.t(), atom()) :: :ok
  def release_body(body, budget \\ HeldDiskBudget)

  def release_body({:file, path, _size} = body, budget) do
    Body.release(body)
    HeldDiskBudget.release(path, budget)
  end

  def release_body(body, _budget), do: Body.release(body)
end
